"""后端的基准对比（toolchain.md 第三节“第六阶段”的第 0 步）：同一套基准用自己的后端（release 的默认）和 LLVM 的 O2（--backend=llvm）
各跑一遍，出每项的中位数、比值（自己的 / LLVM 的，越小越好）和几何平均。

    python tools/bench/backend/compare.py [--time=秒] [--repeat=N] [--basalt=编译器] [--check 自己编的编译器 LLVM 编的编译器] [--out=结果.md]

--repeat：两条路交替各跑 N 遍，每项取最好的那次（单次的噪声常和一步优化的效果一样大）。

--check：再量两个编译器跑 `check selfhost` 的时间（各 3 次取中位数；编译器本体用 build.ps1 默认和 -Llvm 各编一份）。
"""
import argparse
import math
import os
import re
import statistics
import subprocess
import sys
import time

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
LINE = re.compile(r"^(.+?): ([0-9.]+) (ns|us|ms|s) ±")
UNIT = {"ns": 1e-9, "us": 1e-6, "ms": 1e-3, "s": 1.0}


def run_bench(basalt, secs, extra):
    env = dict(os.environ, BASALT_DAEMON="0", BASALT_HOME=ROOT)
    cmd = [basalt, "bench", os.path.join(ROOT, "tools", "bench", "backend"), f"--time={secs}"] + extra
    out = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace", env=env, cwd=ROOT)
    res = {}
    for line in out.stdout.splitlines() + out.stderr.splitlines():
        m = LINE.match(line.strip())
        if m:
            res[m.group(1)] = float(m.group(2)) * UNIT[m.group(3)]
    if not res:
        sys.exit(f"no results from {' '.join(cmd)}:\n{out.stdout[-2000:]}\n{out.stderr[-2000:]}")
    return res


def time_check(basalt, runs=3):
    env = dict(os.environ, BASALT_DAEMON="0", BASALT_HOME=ROOT)
    ts = []
    for _ in range(runs):
        t0 = time.perf_counter()
        subprocess.run([basalt, "check", "selfhost"], capture_output=True, env=env, cwd=ROOT)
        ts.append(time.perf_counter() - t0)
    return statistics.median(ts)


def fmt_time(s):
    for unit, k in (("s", 1.0), ("ms", 1e-3), ("us", 1e-6)):
        if s >= k:
            return f"{s / k:.2f} {unit}"
    return f"{s / 1e-9:.0f} ns"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--time", default="1")
    ap.add_argument("--repeat", type=int, default=1)
    ap.add_argument("--basalt", default=os.path.join(ROOT, "build", "win-debug" if os.name == "nt" else "linux-debug", "basalt.exe" if os.name == "nt" else "basalt"))
    ap.add_argument("--check", nargs=2, metavar=("OWN", "LLVM"))
    ap.add_argument("--out")
    a = ap.parse_args()
    own, llvm = {}, {}
    for _ in range(a.repeat): # 交替跑，取最好的
        for res, extra in ((own, []), (llvm, ["--backend=llvm"])):
            for k, v in run_bench(a.basalt, a.time, extra).items():
                res[k] = min(res.get(k, v), v)
    rows = ["| 基准 | 自己的后端 | LLVM O2 | 比值 |", "|---|---|---|---|"]
    ratios = []
    for name in own:
        if name not in llvm:
            continue
        r = own[name] / llvm[name]
        ratios.append(r)
        rows.append(f"| {name} | {fmt_time(own[name])} | {fmt_time(llvm[name])} | {r:.2f} |")
    if a.check:
        co, cl = time_check(a.check[0]), time_check(a.check[1])
        ratios.append(co / cl)
        rows.append(f"| check selfhost | {fmt_time(co)} | {fmt_time(cl)} | {co / cl:.2f} |")
    geo = math.exp(sum(math.log(r) for r in ratios) / len(ratios))
    rows.append(f"| **几何平均** | | | **{geo:.2f}** |")
    text = "\n".join(rows)
    print(text)
    if a.out:
        open(a.out, "w", encoding="utf-8", newline="\n").write(text + "\n")


if __name__ == "__main__":
    main()

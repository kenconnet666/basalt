"""本机跑用例时跳过的那些（只在别的系统上跑的、查竞争的、慢的）只查一遍：报出来的和标着的期望对不上就列出来

    python tools/check/elsewhere.py build/win-debug/basalt.exe

新加一种警告时，本机的 test-cases 全过、CI 上才红：r779 的 S110 点到了 run/tsan.bsl，它只在 Linux 上跑（2027-01-02）。
按用例要的系统查（没说的按 x86_64-linux），不编、不链、不跑。

运行用例再全按 32 位查一遍：8 字节的原子量没写 @align(8) 在那里是错误，本机看不出来（r786 加了这条检查，自己的两个用例
没改，CI 上才红）。"""
import os
import pathlib
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

exe = str(pathlib.Path(sys.argv[1]).resolve())
root = pathlib.Path(__file__).resolve().parents[2]
env = {**os.environ, "BASALT_HOME": str(root), "BASALT_DAEMON": "0"}
TARGETS = {"linux": "x86_64-linux", "macos": "aarch64-macos", "android": "aarch64-android", "wasm32": "wasm32-wasi"}


def skipped(text):
    """本机不跑它的话，按哪个系统查；跑的是 None"""
    if m := re.search(r"^// #only: *([^\n:：]*)", text, re.M):
        words = re.findall(r"[\w-]+", m[1])
        return None if "windows" in words or not words else next((TARGETS[w] for w in words if w in TARGETS), None)
    if re.search(r"^// #sanitize: *thread", text, re.M) or re.search(r"^// #not: *[^\n]*\bwindows\b", text, re.M):
        return "x86_64-linux"
    if re.search(r"^// #tags: *slow", text, re.M):
        return ""  # 本机的系统
    return None


def one(job):
    path, target = job
    text = path.read_text("utf-8")
    wanted = {i for i, line in enumerate(text.splitlines(), 1) if "// #error(" in line}
    r = subprocess.run([exe, "check", path.relative_to(root).as_posix(), *([f"--target={target}"] if target else [])], cwd=root,
                       env=env, capture_output=True, text=True, encoding="utf-8", errors="replace", stdin=subprocess.DEVNULL)
    out = []
    for line in (r.stdout + r.stderr).splitlines():
        m = re.match(r"(\S+\.bsl):(\d+):\d+: (?:warning|error)\[", line)
        if "error[C001]" in line:  # 要那个系统的 C 头文件，本机没有
            continue
        if m and not (m[1].endswith(path.name) and int(m[2]) in wanted):
            out.append(line)
    return out


jobs = []
for p in sorted((root / "tests/cases/run").rglob("*.bsl")):
    target = skipped(p.read_text("utf-8"))
    if target is not None:
        jobs.append((p, target))
elsewhere = len(jobs)
for p in sorted((root / "tests/cases/run").rglob("*.bsl")):
    head = p.read_text("utf-8")
    if "atomic" in head and not re.search(r"^// #(not: *[^\n]*(32bit|i686|linux)|only:)", head, re.M):
        jobs.append((p, "i686-linux"))
with ThreadPoolExecutor(8) as pool:
    bad = [x for found in pool.map(one, jobs) for x in found]
print("\n".join(bad[:60]))
print(f"elsewhere: {elsewhere} cases, {len(jobs) - elsewhere} on 32 bits, {len(bad)} problems")
sys.exit(1 if bad or not jobs else 0)

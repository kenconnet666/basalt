"""接着上一次的增量构建，和从头编的，编出来的程序跑起来一不一样：常驻进程留着查好的程序，改了函数体只重查、重生成变了的那几处
（driver/build/live.bsl），漏了一处程序就悄悄是旧的。

    python -X utf8 tools/check/build_same.py --exe build/win-debug/basalt.exe tests/cases/run --files 30 --n 12 --seed 1

拿写着 // #output 的用例（单个文件的），一次改一处（换数字、换加减、删一句、重复一句、换文字、插一句打印，一半的时候改回去），改一次：
同一个常驻进程里接着编一遍、不用常驻进程和缓存从头编一遍，都跑，输出、退出码、报错对不上就打出来，两份留在 basalt-out/build_same。
每个工人一份自己的编译器（拷出来的，各起各的常驻进程）。2026-12-29 加的。
"""
import argparse
import os
import pathlib
import queue
import random
import re
import shutil
import subprocess
import sys
import threading

ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = ROOT / "basalt-out" / "build_same"
SPOT = OUT / f"run_{os.getpid()}"  # 上一趟的常驻进程闲十分钟才退，还占着它那份
EXT = ".exe" if os.name == "nt" else ""
HEAD = re.compile(r"\S+:\d+:\d+: (error|warning)")
NUMBER = re.compile(r"(?<![\w.#\"])\d+(?![\w.])")
STRING = re.compile(r'(?<!\$)"([A-Za-z一-鿿 ]{2,})"')


def body_lines(lines):
    """函数体里、一行就是一整句的"""
    return [i for i, x in enumerate(lines)
            if x.startswith("    ") and x.rstrip().endswith(";") and not x.lstrip().startswith(("//", "}", ".", "\\\\", ")"))]


def change(text, rng):
    lines = text.split("\n")
    at = body_lines(lines)
    if not at:
        return text
    for _ in range(20):
        i = rng.choice(at)
        x, how = lines[i], rng.randrange(7)
        if how == 0 and NUMBER.search(x):
            m = rng.choice(list(NUMBER.finditer(x)))
            y = x[:m.start()] + str(max(0, int(m.group()) + rng.choice([1, 2, -1]))) + x[m.end():]
        elif how == 1 and (" + " in x or " - " in x):
            y = x.replace(" + ", " - ", 1) if " + " in x else x.replace(" - ", " + ", 1)
        elif how == 2:
            y = None
        elif how == 3 and not x.lstrip().startswith(("const ", "var ", "defer", "return", "break", "continue")):
            y = x + "\n" + x
        elif how == 4 and STRING.search(x):
            m = rng.choice(list(STRING.finditer(x)))
            y = x[:m.start(1)] + m.group(1)[::-1] + x[m.end(1):]
        elif how == 5 and "import std.io;" in text:
            y = " " * (len(x) - len(x.lstrip())) + f'io.println("here {rng.randrange(1000)}");\n' + x
        elif how == 6 and re.search(r"\berror\.[a-z_]+", x):  # 会出的错误变了：别处的 switch 要跟着
            y = re.sub(r"\berror\.[a-z_]+", rng.choice(["error.other", "error.odd"]), x, count=1)
        else:
            continue
        return "\n".join(lines[:i] + ([] if y is None else [y]) + lines[i + 1:])
    return text


def run(cmd, env, cwd, limit=60):
    try:
        p = subprocess.run(cmd, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=limit)
        return p.returncode, p.stdout, p.stderr.decode("utf-8", "replace")
    except subprocess.TimeoutExpired:
        return "timeout", b"", ""


def one(path, tools, spot, a):
    """一个用例连着改 a.n 次：（改了几次，接着上次编的有几次，不一样的）"""
    rng = random.Random(f"{a.seed}{path.name}")
    first = path.read_text(encoding="utf-8")
    sides = []
    for name in ("kept", "fresh"):
        (spot / name).mkdir(parents=True)
        sides.append(spot / name)
    env = {**os.environ, "BASALT_HOME": str(ROOT), "BASALT_LIVE": "why"}
    env.pop("CI", None)
    envs = [{**env, "BASALT_DAEMON": "1"}, {**env, "BASALT_DAEMON": "0", "BASALT_FRESH": "0"}]
    exes = [tools / ("basalt" + EXT), tools / ("basalt-core" + EXT)]
    now, bad, tried, followed = first, [], 0, 0
    for step in range(a.n + 1):
        was = now
        if step:
            now = first if now != first and rng.random() < 0.4 else change(now, rng)
        got = []
        for side, e, exe in zip(sides, envs, exes):
            (side / "prog.bsl").write_text(now, encoding="utf-8", newline="\n")
            out = side / ("prog" + EXT)
            out.unlink(missing_ok=True)
            code, _, err = run([str(exe), "build", "prog.bsl", "-o", out.name] + a.flags, e, side, 120)
            if side is sides[0] and step and "from the start again" not in err:
                followed += 1
            # 只比每条的头一行：泛型的实例是哪一处头一个造出来的（note）接着编时留着上次的
            said = "\n".join(x for x in err.split("\n") if HEAD.match(x) or not code == 0 and x.startswith("error"))
            res = (code, said)
            if code == 0 and out.exists():
                c2, o2, e2 = run([str(out)], e, side, 20)
                res += (c2, o2, re.sub(r"0x[0-9a-f]+", "0x", e2.replace(str(side), "")))
            got.append(res)
        if not step and got[1][0] != 0:
            return tried, followed, [f"{path.name}: doesn't build as it is: {got[1][1][:300]}"]
        tried += 1 if step else 0
        if got[0] != got[1]:
            keep = OUT / f"{path.stem}_{step}"
            shutil.rmtree(keep, ignore_errors=True)
            keep.mkdir(parents=True)
            (keep / "was.bsl").write_text(was, encoding="utf-8", newline="\n")
            (keep / "now.bsl").write_text(now, encoding="utf-8", newline="\n")
            (keep / "said.txt").write_text(f"--- kept\n{got[0]!r}\n--- fresh\n{got[1]!r}\n", encoding="utf-8")
            where = next((i for i, (x, y) in enumerate(zip(got[0], got[1])) if x != y), len(got[0]))
            bad.append(f"{path.name} step {step}: {['build exit', 'build says', 'run exit', 'output', 'stderr', 'one ran and the other did not'][min(where, 5)]} differs, see {keep.relative_to(ROOT)}")
            break
    return tried, followed, bad


def main():
    p = argparse.ArgumentParser()
    p.add_argument("where", nargs="+", type=pathlib.Path)
    p.add_argument("--exe", type=pathlib.Path, required=True, help="编译器本体（单个的 basalt-core 也行）")
    p.add_argument("--client", type=pathlib.Path, default=ROOT / "build/win-debug" / ("basalt" + EXT))
    p.add_argument("--n", type=int, default=12)
    p.add_argument("--files", type=int, default=30)
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--jobs", type=int, default=8)
    p.add_argument("--flags", default="", type=str.split)
    a = p.parse_args()
    for old in OUT.glob("run_*"):
        shutil.rmtree(old, ignore_errors=True)
    files = []
    for w in a.where:
        found = [w] if w.is_file() else sorted(w.glob("*.bsl"))
        for f in found:
            t = f.read_text(encoding="utf-8")
            if "// #output" in t and not re.search(r"// #(test|args|fail|flags|link|not|only|release)|import _modules", t):  # 要别的选项、别的文件的不拿
                files.append(f.resolve())
    random.Random(a.seed).shuffle(files)
    todo = queue.Queue()
    for f in files[:a.files]:
        todo.put(f)
    total, lock = [0, 0, 0], threading.Lock()

    def work(k):
        tools = SPOT / f"tools{k}"
        tools.mkdir(parents=True, exist_ok=True)
        shutil.copy2(a.client, tools / ("basalt" + EXT))
        shutil.copy2(a.exe, tools / ("basalt-core" + EXT))
        for lib in a.client.parent.glob("*.dll" if os.name == "nt" else "*.so*"):  # LLVM 一百多兆：硬链接
            if not (tools / lib.name).exists():
                os.link(lib, tools / lib.name)
        while True:
            try:
                f = todo.get_nowait()
            except queue.Empty:
                return
            n, live, bad = one(f, tools, SPOT / f.stem, a)
            with lock:
                total[0] += n
                total[1] += live
                total[2] += len(bad)
                for b in bad:
                    print(b, flush=True)

    ts = [threading.Thread(target=work, args=(k,)) for k in range(a.jobs)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    print(f"{min(len(files), a.files)} programs, {total[0]} edits ({total[1]} went on from the last build), {total[2]} differ")
    return 1 if total[2] else 0


if __name__ == "__main__":
    sys.exit(main())

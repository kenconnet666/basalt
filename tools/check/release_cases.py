"""tests/cases/run 里没标 #release 的也按 release 编一遍、跑一遍，输出要和写着的期望一样。

    python -X utf8 tools/check/release_cases.py build/win-debug/basalt.exe [用例名…] [--jobs N]

平时的用例只跑 debug（标了 // #release 的才两档都跑），只有优化以后才露出来的错看不见：2026-12-31 头一遍就查出
当值的 switch 一支里 &.{ … } 的临时太早让出栈位、内联两处的汇编标号重复定义。改了代码生成（selfhost/llvm）以后跑。
"""

import argparse
import os
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / "basalt-out" / "release_cases"
ENV = {**os.environ, "BASALT_DAEMON": "0", "BASALT_HOME": ROOT.as_posix()}

# 两档本来就不一样的：看的是 debug 档的检查、日志
DEBUG_ONLY = {"freed_marks": "释放了的内存涂成 0xdd", "log": "release 档不打 debug 级别的", "tasks_slow": "任务跑太久的提醒只在 debug 档",
              "heap_leaks": "漏账（--leaks）只在 debug 档记"}
OTHER = re.compile(r"^// ?#(release|checks|pgo|coverage|sanitize|profile|fuzz|hot|test|exit|tags|args|flags|build|target|only|not: ?windows|stderr|stdin)", re.M)
NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)


def flat(s):
    return " ".join(s.split())


def one(job):
    exe, path = job
    text = path.read_text(encoding="utf-8")
    if path.stem in DEBUG_ONLY or OTHER.search(text):
        return None
    want = [flat(x) for x in re.findall(r"^// ?#output: ?(.*)$", text, re.M)]
    out = OUT / (path.stem + (".exe" if os.name == "nt" else ""))
    p = subprocess.run([exe, "build", path.as_posix(), "--release", "-o", out.as_posix()], cwd=ROOT, env=ENV,
                       stdin=subprocess.DEVNULL, capture_output=True, creationflags=NO_WINDOW)
    said = (p.stdout + p.stderr).decode("utf-8", "replace")
    if p.returncode:
        return f"{path.stem}: doesn't build\n{said[-800:]}"
    try:
        r = subprocess.run([out], cwd=ROOT, env=ENV, stdin=subprocess.DEVNULL, capture_output=True, timeout=120, creationflags=NO_WINDOW)
    except subprocess.TimeoutExpired:
        return f"{path.stem}: still running after 120 s"
    finally:
        for x in (out, out.with_suffix(".pdb")):
            try:
                x.unlink(missing_ok=True)
            except OSError:  # 刚退出的程序，杀毒软件还拿着
                pass
    got = flat(r.stdout.decode("utf-8", "replace"))
    missing = [x for x in want if x not in got]
    if r.returncode == 0 and not missing:
        return True
    return f"{path.stem}: exit {r.returncode}, missing {missing[:3]}\n  got: {got[-300:]}\n{r.stderr.decode('utf-8', 'replace')[:600]}"


def main():
    p = argparse.ArgumentParser()
    p.add_argument("exe", type=Path)
    p.add_argument("names", nargs="*")
    p.add_argument("--jobs", type=int, default=max(4, (os.cpu_count() or 8) // 3))
    o = p.parse_args()
    OUT.mkdir(parents=True, exist_ok=True)
    folder = ROOT / "tests" / "cases" / "run"
    files = [folder / f"{n}.bsl" for n in o.names] or sorted(folder.glob("*.bsl"))
    with ThreadPoolExecutor(o.jobs) as pool:
        results = list(pool.map(one, [(o.exe.resolve().as_posix(), f) for f in files]))
    bad = [r for r in results if isinstance(r, str)]
    for r in bad:
        print("FAIL " + r)
    print(f"release_cases: {sum(r is True for r in results)} passed, {len(bad)} failed, {sum(r is None for r in results)} skipped")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())

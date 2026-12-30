# basalt translate-c 的对拍：C 原版用 clang 编，翻出来的用 basalt 编（调试版、发布版），比输出和退出码。
#   python -X utf8 tests/translate/check.py <basalt> [文件.c… [-- clang 的选项…]]
# 不给文件：这个文件夹里的几个。别的 C 库随便拿来试（整个 Lua：onelua.c -- -DLUA_USE_JUMPTABLE=0 -DMAKE_LUA）。
import json
import os
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent


def run(argv, **kw):
    return subprocess.run([str(x) for x in argv], capture_output=True, timeout=600, stdin=subprocess.DEVNULL, **kw)


def words(p):
    return (p.stdout.replace(b"\r\n", b"\n"), p.returncode)


def one(basalt, clang, file, flags, tmp):
    name = file.stem
    exe = tmp / f"{name}-c.exe"
    p = run([clang, "-w", "-O1", *flags, file, "-o", exe, *([] if os.name == "nt" else ["-lm"])])
    if p.returncode:
        return f"{name}: clang can't build it\n{p.stderr.decode(errors='replace')[:2000]}"
    want = words(run([exe]))
    out = tmp / f"{name}.bsl"
    p = run([basalt, "translate-c", file, "-o", out, *flags])
    said = (p.stdout + p.stderr).decode(errors="replace")
    if p.returncode or "not translated" in said:
        return f"{name}: translate-c: {said[:2000]}"
    # 树有两个来处（进程内的 clang 写的紧凑的、clang 吐的 JSON）：翻出来要一样。offsetof 取哪个字段只有前一种说得出
    other = tmp / f"{name}-json.bsl"
    p = run([basalt, "translate-c", file, "-o", other, *flags], env={**os.environ, "BASALT_CLANG_PROCESS": "1"})
    said = (p.stdout + p.stderr).decode(errors="replace")
    if p.returncode or "not translated" not in said and other.read_bytes() != out.read_bytes():
        lines = zip(out.read_text(encoding="utf-8").splitlines(), other.read_text(encoding="utf-8").splitlines())
        x = next((x for x in lines if x[0] != x[1]), ("", "")) if other.exists() else ("", said[:1000])
        return f"{name}: the tree from JSON gives something else\n  {x[0]}\n  {x[1]}"
    for mode in ["", "--release"]:
        exe = tmp / f"{name}{mode}.exe"
        p = run([basalt, "build", out, "-o", exe, f"--out-dir={tmp / (name + mode + '-out')}", *([mode] if mode else [])])
        if p.returncode or not exe.exists():
            said = (p.stdout + p.stderr).decode(errors="replace")
            return f"{name}{mode}: doesn't build\n" + "\n".join(l for l in said.splitlines() if "warning" not in l)[:3000]
        q = run([exe])
        if words(q) != want:
            return (f"{name}{mode}: differs (exit {want[1]} / {q.returncode})\n--- C\n{want[0].decode(errors='replace')[:1500]}"
                    f"\n--- basalt\n{q.stdout.decode(errors='replace')[:1500]}{q.stderr.decode(errors='replace')[:800]}")
    return ""


def main():
    args = sys.argv[1:]
    flags = []
    if "--" in args:
        flags = args[args.index("--") + 1:]
        args = args[:args.index("--")]
    basalt = Path(args[0]).resolve()
    files = [Path(x).resolve() for x in args[1:]] or sorted(HERE.glob("*.c"))
    clang = Path(json.loads(run([basalt, "env"]).stdout)["clang"] or "missing")
    if not clang.exists():
        sys.exit(f"no clang in the toolchain ({clang})")
    with tempfile.TemporaryDirectory(prefix="basalt-translate-") as tmp:
        with ThreadPoolExecutor(4) as pool:
            bad = [x for x in pool.map(lambda f: one(basalt, clang, f, flags, Path(tmp)), files) if x]
    for x in bad:
        print(x)
    print(f"translate-c: {len(files) - len(bad)} the same, {len(bad)} not")
    return 1 if bad else 0


sys.exit(main())

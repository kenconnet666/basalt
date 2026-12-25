"""写错一处，编译器报几条：每次在一个文件里只改一处（改错一个名字、漏一个参数、漏一个符号），查一遍，数报了几条。
一处错只该说一处——报一串的不是连带的就是没说清楚。改了语法的恢复、检查器的报错以后量一下，前后比。

    python tools/check/one_mistake.py C:/code/basalt-ui kit dom              # 在这些文件夹里挑，300 次
    python tools/check/one_mistake.py C:/code/basalt-ui kit --kinds=sym --n=600 --seed=7
    python tools/check/one_mistake.py C:/code/basalt-ui kit --show=2         # 报了两条以上的都列出来
    python tools/check/one_mistake.py C:/code/basalt-ui kit --only=36        # 只做第 36 次，原样打出来

被查的文件夹先整个拷一份（一个线程一份），原来的不动。同一个种子每次改的一样。
"""
import concurrent.futures as cf
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))).replace("\\", "/")
KEYWORDS = set("""const var fn pub return if else for while switch struct enum union import try catch and or null true false in
comptime test defer errdefer break continue self as undefined use error""".split())
SKIP = shutil.ignore_patterns("basalt-out", ".git", "node_modules", "shots")

opts = dict(a[2:].split("=", 1) for a in sys.argv[1:] if a.startswith("--") and "=" in a)
args = [a for a in sys.argv[1:] if not a.startswith("--")]
if not args:
    sys.exit(__doc__)
src = args[0]
exe = opts.get("exe", f"{ROOT}/build/win-debug/basalt.exe" if os.name == "nt" else f"{ROOT}/build/linux-debug/basalt")
env = dict(os.environ, BASALT_DAEMON="0", BASALT_HOME=opts.get("home", ROOT))
kinds = opts.get("kinds", "name,name,member,arg,sym").split(",")
total, seed, show = int(opts.get("n", 300)), int(opts.get("seed", 1)), int(opts.get("show", 0))
workers = int(opts.get("jobs", 16))


def sources():
    for d in args[1:] or ["."]:
        for at, dirs, names in os.walk(os.path.join(src, d)):
            dirs[:] = sorted(x for x in dirs if x not in ("basalt-out", "node_modules", ".git"))
            for n in sorted(names):
                if n.endswith(".bsl") and not n.endswith("_test.bsl"):
                    yield os.path.relpath(os.path.join(at, n), src).replace("\\", "/")


files = list(dict.fromkeys(sources()))


def mutate(text, r):
    """改一处：给（哪一类、位置、改过的全文、改掉的字）。注释、字符串里的不改"""
    code = re.sub(r'//[^\n]*|"(?:\\.|[^"\\\n])*"|\\\\[^\n]*', lambda m: " " * len(m[0]), text)
    kind = r.choice(kinds)
    pattern = {
        "name": r"(?<![\w.#@])[A-Za-z_]\w{2,}(?!\w)",
        "member": r"(?<=\.)[a-z_]\w{2,}(?!\w)",
        "arg": r", \w+(?=[,)])",
        "sym": r"[;(){}\],]",
    }[kind]
    found = [m for m in re.finditer(pattern, code) if m[0] not in KEYWORDS]
    if not found:
        return None
    m = r.choice(found)
    new = m[0] + "x" if kind in ("name", "member") else ""
    return kind, m.start(), text[: m.start()] + new + text[m.end() :], m[0]


def one(i, folder):
    r = random.Random(seed * 100003 + i)
    name = r.choice(files)
    path = os.path.join(folder, name)
    with open(path, encoding="utf-8", newline="") as f:
        old = f.read()
    change = mutate(old, r)
    if change is None:
        return None
    kind, at, new, what = change
    try:
        with open(path, "w", encoding="utf-8", newline="") as f:
            f.write(new)
        try:
            q = subprocess.run([exe, "check", path], env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=120)
            said, rc = (q.stdout + q.stderr).decode("utf-8", "replace"), q.returncode
        except subprocess.TimeoutExpired:
            said, rc = "TIMEOUT", -1
    finally:
        with open(path, "w", encoding="utf-8", newline="") as f:
            f.write(old)
    errs = re.findall(r"^\S.*?:(\d+):(\d+): error\[(\w+)\]: (.*)$", said, re.M)
    line = old[:at].count("\n") + 1
    return dict(i=i, file=name, kind=kind, what=what, line=line, was=old.split("\n")[line - 1].strip(), rc=rc, errs=errs,
                said=said.replace(folder.replace("\\", "/") + "/", ""))


def run(w):
    folder = os.path.join(base, f"w{w}", os.path.basename(os.path.normpath(src)))
    shutil.copytree(src, folder, ignore=SKIP)
    return [x for x in (one(i, folder) for i in range(w, total, workers)) if x]


base = tempfile.mkdtemp(prefix="basalt-one-mistake-")
try:
    if "only" in opts:
        folder = os.path.join(base, os.path.basename(os.path.normpath(src)))
        shutil.copytree(src, folder, ignore=SKIP)
        x = one(int(opts["only"]), folder)
        print(f"{x['file']}:{x['line']} 去掉 / 改错 {x['what']!r}：{x['was']}\n{x['said']}")
        sys.exit()
    with cf.ThreadPoolExecutor(workers) as pool:
        res = sorted((x for part in pool.map(run, range(workers)) for x in part), key=lambda x: x["i"])
finally:
    shutil.rmtree(base, ignore_errors=True)
bad = [x for x in res if x["errs"]]
once = sum(len(x["errs"]) == 1 for x in bad)
print(f"改错 {len(res)} 次，报错的 {len(bad)} 次；只报一条的 {once} 次（{once * 100 / max(len(bad), 1):.0f}%），"
      f"最多一次 {max((len(x['errs']) for x in bad), default=0)} 条")
print("各报几条：", " ".join(f"{k}:{sum(min(len(x['errs']), 10) == k for x in bad)}" for k in range(1, 11)), "（10 是十条以上）")
for x in res:
    if x["rc"] not in (0, 1):
        print(f"崩溃 / 超时 {x['rc']}：第 {x['i']} 次 {x['file']}:{x['line']} {x['what']!r}")
for x in sorted(bad, key=lambda x: -len(x["errs"])):
    if show and len(x["errs"]) >= show:
        print(f"== 第 {x['i']} 次 {x['file']}:{x['line']} {x['kind']} {x['what']!r} | {x['was'][:120]}")
        for line, col, code, message in x["errs"][:6]:
            print(f"     {line}:{col} {code} {message[:150]}")

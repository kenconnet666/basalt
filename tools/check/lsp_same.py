"""改来改去以后的分析，和拿同样的文字从头查一遍的，一不一样：编辑器里的增量重查留下旧东西（报错不消、颜色不对、
悬停到以前的类型），只有连着改才露得出来，单看一次的检查查不到。

    python -X utf8 tools/check/lsp_same.py tests/cases/run std/core --exe build/win-debug/basalt.exe --files 30 --n 20 --seed 1

每个文件开一个语言服务，连着改 --n 次（随机改一处：换掉、删掉一个词，或者打到一半；一半的时候再改回原样），每改一次收诊断和着色；
同样的文字交给另一个刚打开它的服务，两边对不上就打出来。2026-12-29 加的。
"""
import argparse
import concurrent.futures
import json
import pathlib
import random
import re
import sys
import threading
import time

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import lsp_coverage as cov

ROOT = pathlib.Path(__file__).resolve().parents[2]
WORD = re.compile(r'"(?:\\.|[^"\\\n])*"|[A-Za-z_]\w*|#\w+|\d[\w.]*|[^\s\w]')


CODE = re.compile(r"[A-Z]\d+")


class Lsp(cov.Lsp):
    """多留一份诊断的通知：文件 → 最近一次的诊断"""

    def __init__(self, *a):
        self.said = {}
        self.last = 0.0
        super().__init__(*a)

    def _pump(self):
        out = self.p.stdout
        try:
            while True:
                n = 0
                while True:
                    line = out.readline()
                    if not line:
                        raise OSError("eof")
                    line = line.strip()
                    if not line:
                        break
                    k, v = line.split(b":", 1)
                    if k.lower() == b"content-length":
                        n = int(v)
                m = json.loads(out.read(n))
                with self.cv:
                    self.last = time.monotonic()
                    if "id" in m and "method" not in m:
                        self.got[m["id"]] = m
                    elif m.get("method") == "textDocument/publishDiagnostics":
                        p = m["params"]
                        self.said[p["uri"].lower()] = p["diagnostics"]
                    self.cv.notify_all()
        except (OSError, ValueError):
            with self.cv:
                self.dead = True
                self.cv.notify_all()

    def look(self, uri, quiet=0.3):
        """现在的着色和诊断：诊断的通知不带版本、没有就不发，等它静下来（quiet 秒没有新的）；优化备注（代号不是字母加数字的）不算"""
        self.call("textDocument/semanticTokens/full", {"textDocument": {"uri": uri}})
        begun = time.monotonic()  # 停手一会儿以后服务会从头查一遍兜底：再等的那一次要等到它
        while time.monotonic() - max(self.last, begun) < quiet:
            time.sleep(0.05)
        toks = self.call("textDocument/semanticTokens/full", {"textDocument": {"uri": uri}})
        with self.cv:
            ds = next((d for k, d in self.said.items() if same_file(k, uri)), [])
        return (toks or {}).get("data"), sorted(
            (d["range"]["start"]["line"], d["range"]["start"]["character"], str(d.get("code")), d["message"])
            for d in ds if CODE.fullmatch(str(d.get("code"))))


def same_file(a, b):
    return a.replace("%3a", ":").lower() == b.replace("%3A", ":").replace("%3a", ":").lower()


def change(text, rng):
    ms = [m for m in WORD.finditer(text) if not text[text.rfind("\n", 0, m.start()) + 1:m.start()].lstrip().startswith("//")]
    if len(ms) < 8:
        return text
    m = rng.choice(ms)
    how = rng.randrange(4)
    new = {0: "", 1: rng.choice(ms).group(), 2: m.group()[:rng.randrange(0, len(m.group()) + 1)],
           3: m.group() + " " + rng.choice(ms).group()}[how]
    return text[:m.start()] + new + text[m.end():]


def one(job):
    path, seed, a = job
    rng = random.Random(f"{seed}{path.name}")
    first = path.read_text(encoding="utf-8")
    uri = path.as_uri()
    logs = ROOT / "basalt-out" / "same"
    logs.mkdir(parents=True, exist_ok=True)
    log_path = logs / (re.sub(r"[^\w.]+", "_", str(path.relative_to(ROOT) if path.is_relative_to(ROOT) else path)) + ".log")
    log = open(log_path, "wb")
    bad, tried = [], 0
    kept, fresh = Lsp([str(a.exe), "lsp"], log, {}), Lsp([str(a.exe), "lsp"], log, {})
    try:
        kept.open(uri, first)
        kept.look(uri)
        now, steps = first, []
        for v in range(2, a.n + 2):
            back = now != first and rng.random() < 0.5
            if a.keep:
                (ROOT / "basalt-out" / "same" / f"{path.stem}.v{v - 1}.bsl").write_text(now, encoding="utf-8", newline="\n")
            was, now = now, first if back else change(now, rng)
            steps.append("back to the start" if back else "changed")
            kept.send("textDocument/didChange", {"textDocument": {"uri": uri, "version": v}, "contentChanges": [{"text": now}]}, notify=True)
            fresh.said.clear()
            fresh.open(uri, now)
            x, y = kept.look(uri), fresh.look(uri)
            tried += 1
            if x != y:  # 也许只是慢：都再等一会儿
                x, y = kept.look(uri, 4), fresh.look(uri, 4)
            fresh.close_doc(uri)
            if x == y:
                continue
            what = []
            if x[0] != y[0]:
                what += tell_colors(now, x[0], y[0])[:4]
            for d in (x[1] or []):
                if d not in (y[1] or []):
                    what.append(f"only after editing: {d[0] + 1}:{d[1] + 1} [{d[2]}] {d[3][:150]}")
            for d in (y[1] or []):
                if d not in (x[1] or []):
                    what.append(f"only when fresh:    {d[0] + 1}:{d[1] + 1} [{d[2]}] {d[3][:150]}")
            keep = ROOT / "basalt-out" / "same"
            keep.mkdir(exist_ok=True)
            (keep / f"{path.stem}_{v}.bsl").write_text(now, encoding="utf-8", newline="\n")
            (keep / f"{path.stem}_{v}.was.bsl").write_text(was, encoding="utf-8", newline="\n")
            bad.append(f"{path.name} after {v - 1} edits ({steps[-1]}): basalt-out/same/{path.stem}_{v}.bsl\n    " + "\n    ".join(what[:8]))
            break  # 后面的多半是同一处带出来的
    except RuntimeError as e:
        time.sleep(0.5)  # 等它把栈写完
        said = log_path.read_text(encoding="utf-8", errors="replace").strip().splitlines()
        bad.append(f"{path}: the server went down ({e}); its log, {log_path}:\n    " + "\n    ".join(said[-24:]))
    for s in (kept, fresh):
        s.close()
    return tried, bad


def colored(text, data):
    """着色的数列 → （行, 列, 字, 种类, 修饰）"""
    lines, out, line, col = text.split("\n"), [], 0, 0
    for i in range(0, len(data or []), 5):
        dl, dc, n, kind, mods = data[i:i + 5]
        line, col = line + dl, dc if dl else col + dc
        out.append((line + 1, col + 1, lines[line].encode("utf-16-le")[col * 2:(col + n) * 2].decode("utf-16-le"), kind, mods))
    return out


def tell_colors(text, x, y):
    x, y = set(colored(text, x)), set(colored(text, y))
    return [f"color {'after editing' if c in x else 'when fresh'}: {c[0]}:{c[1]} '{c[2]}' kind {c[3]} mods {c[4]}" for c in sorted(x ^ y)]


def step(a):
    """--step 甲.bsl 乙.bsl：开着甲，换成乙，和从头打开乙的比（同一个路径）"""
    texts = [pathlib.Path(x).read_text(encoding="utf-8") for x in a.where]
    log = open(ROOT / "basalt-out" / "lsp_same_step.log", "wb")
    uri = (a.at or ROOT / "basalt-out" / "same" / "step.bsl").resolve().as_uri()
    kept, fresh = Lsp([str(a.exe), "lsp"], log, {}), Lsp([str(a.exe), "lsp"], log, {})
    kept.open(uri, texts[0])
    kept.look(uri, 1)
    for v, t in enumerate(texts[1:], 2):
        kept.send("textDocument/didChange", {"textDocument": {"uri": uri, "version": v}, "contentChanges": [{"text": t}]}, notify=True)
        x = kept.look(uri, 1)
    fresh.open(uri, texts[-1])
    y = fresh.look(uri, 1)
    print("\n".join(tell_colors(texts[-1], x[0], y[0])[:20]) or "colors same")
    for d in sorted(set(x[1]) | set(y[1])):
        print("both " if d in x[1] and d in y[1] else "edit " if d in x[1] else "fresh", f"{d[0] + 1}:{d[1] + 1} [{d[2]}] {d[3][:160]}")
    kept.close()
    fresh.close()


def main():
    p = argparse.ArgumentParser()
    p.add_argument("where", nargs="+")
    p.add_argument("--root", type=pathlib.Path, default=ROOT)
    p.add_argument("--exe", type=pathlib.Path, required=True)
    p.add_argument("--n", type=int, default=20)
    p.add_argument("--files", type=int, default=30, help="每个路径最多挑几个文件")
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--jobs", type=int, default=8)
    p.add_argument("--step", action="store_true", help="路径是同一个文件的几个版本，照着一步步改")
    p.add_argument("--keep", action="store_true", help="每一步都存下来（basalt-out/same/名字.v几.bsl），好拿 --step 重放")
    p.add_argument("--at", type=pathlib.Path, help="--step 时当成哪个文件（要它旁边的模块的）")
    a = p.parse_args()
    cov.WORKSPACE = a.root.resolve()
    a.exe = a.exe.resolve()
    if a.step:
        return step(a)
    files = []
    for w in a.where:
        at = (a.root / w).resolve()
        found = [at] if at.is_file() else sorted(f for f in at.rglob("*.bsl") if "basalt-out" not in f.parts and f.stat().st_size < 60000)
        random.Random(a.seed).shuffle(found)
        files += found[:a.files]
    tried, bad = 0, []
    with concurrent.futures.ThreadPoolExecutor(a.jobs) as pool:
        for n, b in pool.map(one, [(f, a.seed, a) for f in files]):
            tried += n
            for x in b:
                print(x, flush=True)
            bad += b
    print(f"{len(files)} files, {tried} edits, {len(bad)} differ")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())

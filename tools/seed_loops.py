"""只给不认识 for-in 的旧种子准备第一级输入。升级种子后与 seed_stage.cmake 的适配一起删除。"""
import os
from pathlib import Path
import re
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

OPEN = {"l_paren", "l_bracket", "l_brace", "dot_brace", "hole_begin"}
CLOSE = {"r_paren", "r_bracket", "r_brace", "hole_end"}


def tokens(seed, path, src):
    # 使用种子自己的词法分析器。行列按码点计数，注释、字符串和测试里的源码片段不产生 kw_for。
    starts = [0] + [m.end() for m in re.finditer("\n", src)]
    out = subprocess.check_output([seed, "dump", "tokens", path], env={**os.environ, "BASALT_DAEMON": "0"})
    for m in re.finditer(r"^(\d+):(\d+) (\w+)(?: ([^\r\n]*))?", out.decode("utf-8"), re.M):
        yield starts[int(m[1]) - 1] + int(m[2]) - 1, m[3], m[4]


def header(src, ts, i, inline, group):
    start = ts[i][0]
    j = i + 1
    if ts[j][1] == "kw_await":
        j += 1
    if ts[j][1] == "l_paren":
        return None
    # 变量可以按引用绑定或解构。只认顶层的 in。
    depth = 0
    for k in range(j, len(ts)):
        pos, kind, word = ts[k]
        if depth == 0 and word == "in" and k > j:
            break
        depth += (kind in OPEN) - (kind in CLOSE)
    else:
        raise ValueError("missing in")
    capture = src[ts[j][0]:pos].strip()
    j = k + 1
    comptime = ts[j][1] == "kw_comptime"
    j += int(comptime)
    at = ts[j][0]
    parts = []
    # 只还原循环操作数的数学区间。下标、数组类型、调用实参里的 .. 不变。
    for k in range(j, len(ts)):
        pos, kind, _ = ts[k]
        if depth == 0 and kind in ("comma", "l_brace"):
            item = src[at:pos].strip()
            if ts[j][1] == "l_bracket" and dots is not None:
                if item[-1] not in ")]":
                    raise ValueError(item)
                item = src[at + 1:dots] + ("..=" if item[-1] == "]" else "..") + src[dots + 2:at + len(item) - 1]
            parts.append(item)
            if kind == "l_brace":
                break
            j = k + 1
            at = ts[j][0]
        if k == j:
            dots = None
        if kind == "dot2" and depth == 1:
            dots = pos
        depth += (kind in OPEN) - (kind in CLOSE)
    else:
        raise ValueError("missing loop body")
    source = ", ".join(parts)
    prefix = "for await" if ts[i + 1][1] == "kw_await" else "for"
    if inline and (comptime or source.startswith(("#fields(", "#params(", "#parts(", "#decls("))
                   or (group and source == "fs" and capture == "f")):
        prefix = "inline " + prefix
    elif comptime:
        source = "comptime " + source
    return start, pos, f"{prefix} ({source}) |{capture}| "


def convert(seed, path, inline):
    src = path.read_text(encoding="utf-8")
    if path.name == "cimport.bsl":
        src = src.replace("['0'..'7'] =>", "'0'...'7' =>")
        path.write_bytes(src.encode("utf-8"))
    if "for " not in src:
        return
    ts = list(tokens(seed, path, src))
    group = path.parts[-3:] == ("std", "io", "group.bsl")
    edits = [header(src, ts, i, inline, group) for i, t in enumerate(ts) if t[1] == "kw_for"]
    for edit in reversed(edits):
        if edit:
            a, b, text = edit
            src = src[:a] + text + src[b:]
    if edits:
        path.write_bytes(src.encode("utf-8"))


if __name__ == "__main__":
    seed, folder, mode = sys.argv[1:]
    root = Path(folder).resolve()
    if root.name != "seed-input":
        raise SystemExit("expected the seed-input copy")
    with ThreadPoolExecutor(6) as pool:
        list(pool.map(lambda path: convert(seed, path, mode == "inline"), root.rglob("*.bsl")))

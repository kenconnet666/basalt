#!/usr/bin/env python3
"""orelse 换成 ??；“取值、判空离开”的两三句合回一句。默认预览，--write 落盘。"""
import argparse
import re
from pathlib import Path

# 离开语句：单行
LEAVE = r"(?:return\b[^\n]*;|continue\b[^\n]*;|break\b[^\n]*;|#unreachable;|#panic\([^\n]*\);|\{ [^\n]* \})"
PAIR = re.compile(
    r"^(?P<i>[ \t]*)const (?P<n>\w+)(?:: \?(?P<t>[^=\n]+?))? = (?P<e>[^\n]+);\n"
    r"(?P=i)if \((?P=n) == null\) (?P<l>" + LEAVE + r")\n", re.M)
USE = re.compile(r"(?P<i>[ \t]*)(?P<head>(?:var \w+(?:: [^=\n]+?)? =|[\w.\[\]* ]+? =)) (?P<n>\w+);\n")
CODE = re.compile(r'("(?:[^"\\\n]|\\.)*"|\'(?:[^\'\\\n]|\\.)*\'|//[^\n]*|^[ \t]*\\\\[^\n]*|\borelse\b)', re.M)


def joined(e, leave):
    if leave.startswith("{"):
        return f"{e} ?? {leave};"
    return f"{e} ?? {leave}"


def safe(e, name, leave):
    # catch / if 开头的式子后面直接接 ?? 会换了结合；离开语句里用到这个名字的不合
    bare = re.sub(r"\([^()]*\)", "", re.sub(r"\([^()]*\)", "", e))
    return not re.search(r"\b(catch|if)\b|\?\?", bare) and not re.search(rf"\b{name}\b", leave) and not e.rstrip().endswith("{")


def merge(text):
    out, pos, count = [], 0, 0
    for m in PAIR.finditer(text):
        if m.start() < pos:
            continue
        i, n, t, e, leave = m.group("i", "n", "t", "e", "l")
        if not safe(e, n, leave):
            continue
        end = m.end()
        if n.startswith("found_"):
            # found_x 只为判空起的名：下一句接走它的话三句合一
            u = USE.match(text, end)
            if not u or u.group("n") != n or u.group("i") != i or re.search(rf"\b{n}\b", text[u.end():]):
                continue
            new, end = f"{i}{u.group('head')} {joined(e, leave)}\n", u.end()
        else:
            ty = f": {t.strip()}" if t else ""
            new = f"{i}const {n}{ty} = {joined(e, leave)}\n"
        out += [text[pos:m.start()], new]
        pos, count = end, count + 1
    out.append(text[pos:])
    return "".join(out), count


def rename(text):
    count = 0

    def one(m):
        nonlocal count
        if m.group(1) != "orelse":
            return m.group(1)
        count += 1
        return "??"

    return CODE.sub(one, text), count


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--write", action="store_true")
    ap.add_argument("paths", nargs="+", type=Path)
    args = ap.parse_args()
    merged = renamed = 0
    for root in args.paths:
        for f in sorted(root.rglob("*.bsl") if root.is_dir() else [root]):
            if "basalt-out" in f.parts:
                continue
            raw = f.read_bytes().decode("utf-8")
            text = raw.replace("\r\n", "\n")
            text, a = merge(text)
            text, b = rename(text)
            merged, renamed = merged + a, renamed + b
            if args.write and (a or b):
                f.write_bytes((text.replace("\n", "\r\n") if "\r\n" in raw else text).encode("utf-8"))
    print(f"{merged} merged, {renamed} orelse renamed")


if __name__ == "__main__":
    main()

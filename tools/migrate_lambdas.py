"""用上一版 Basalt 的 AST 给 lambda 加 =>。默认只预览，--write 才写入，语法错误的文件不改。"""
import argparse
import concurrent.futures
import os
from pathlib import Path
import re
import subprocess

SITE = re.compile(rb"^( *)\S+ lambda (\d+)-(\d+)")
BODY = re.compile(rb"^body \w+ (\d+)-")


def rewrite(data, tree):
    lines = tree.splitlines()
    offsets = []
    for i, line in enumerate(lines):
        match = SITE.match(line)
        if not match:
            continue
        depth = len(match[1]) + 2
        start, end = map(int, match.groups()[1:])
        for j in range(i + 1, len(lines)):
            if not lines[j].startswith(b" " * depth):
                raise ValueError(f"missing lambda body at {start}")
            body = BODY.match(lines[j][depth:])
            if body:
                break
        else:
            raise ValueError(f"missing lambda body at {start}")
        # 只读参数与函数体之间的分隔符，嵌套 lambda 按各自节点的字节范围处理。
        head = data[start:int(body[1])]
        if b"//" in head:
            raise ValueError(f"check comment in lambda header at {start}")
        close = head.rfind(b"|")
        if not (0 <= start < end <= len(data)) or close <= 0 or not head.startswith(b"|"):
            raise ValueError(f"invalid lambda span at {start}")
        if head[close + 1:].lstrip().startswith(b"=>"):
            continue
        offsets.append(start + close + 1)
    if len(set(offsets)) != len(offsets):
        raise ValueError("duplicate lambda header")
    out = bytearray(data)
    for at in sorted(offsets, reverse=True):
        out[at:at] = b" =>" if data[at:at+1].isspace() else b" => "
    return bytes(out), len(offsets)


def inspect(compiler, path):
    data = path.read_bytes()
    if data.count(b"|") < 2:
        return None
    p = subprocess.run([compiler, "dump", "ast", path], capture_output=True, timeout=90,
                       env={**os.environ, "BASALT_DAEMON": "0"})
    if p.returncode:
        raise ValueError(f"{path}: {p.stderr.decode(errors='replace')[:160]}")
    try:
        out, count = rewrite(data, p.stdout)
    except ValueError as exc:
        raise ValueError(f"{path}: {exc}") from exc
    return (path, data, out, count) if count else None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler")
    parser.add_argument("paths", nargs="+", type=Path)
    parser.add_argument("--write", action="store_true")
    args = parser.parse_args()
    files = set()
    for p in args.paths:
        if not p.exists():
            parser.error(f"missing path: {p}")
        files.update([p] if p.is_file() else (f for f in p.rglob("*.bsl")
                     if not {"build", "basalt-out", ".git"}.intersection(f.parts)))
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        changes = list(filter(None, pool.map(lambda p: inspect(args.compiler, p), sorted(files))))
    for path, data, out, count in changes:
        print(path, count)
        if args.write:
            if data != path.read_bytes():
                raise RuntimeError(f"file changed during migration: {path}")
            path.write_bytes(out)
    print(f"{len(changes)} files, {sum(item[-1] for item in changes)} lambdas")


if __name__ == "__main__":
    main()

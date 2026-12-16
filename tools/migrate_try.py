"""用仍能解析 try 的 Basalt 导出 AST，按字节范围迁移。默认预览，--write 才落盘。"""
import argparse
import concurrent.futures
from pathlib import Path
import os
import re
import subprocess

SITE = re.compile(rb"(?m)^\s*\w+ try_expr (\d+)-(\d+)")


def rewrite(src, tree):
    # 不修改字符串、注释和同名字段。子表达式先结束，外层的 catch 才能排在它后面。
    sites = [(int(a), int(b)) for a, b in SITE.findall(tree)]
    if not sites:
        return src, 0
    words = set(re.findall(rb"[A-Za-z_]\w*", src))
    name = next((s for s in (b"err", b"cause", b"failure", b"caught") if s not in words), None)
    if name is None:
        n = 1
        while b"caught_%d" % n in words:
            n += 1
        name = b"caught_%d" % n
    edits = []
    for start, end in sites:
        if not 0 <= start < end <= len(src) or src[start:start+3] != b"try":
            raise ValueError(f"invalid try span {start}-{end}")
        before = src[src.rfind(b"\n", 0, start) + 1:start].rstrip()
        after = src[end:].lstrip()[:1]
        if before.endswith(b"|>"):
            raise ValueError("move the pipeline argument into the call before migration")
        # catch 优先级低于算术。嵌入较大表达式时用括号固定原来的求值位置。
        simple = (not before or before.endswith((b"(", b",", b"=>", b"return", b"{"))
                  or re.search(rb"(?:^|\s)=(?:\s*)$", before))
        wrap = not (simple and after in (b";", b")", b",", b"}"))
        stop = start + 3
        while stop < end and src[stop] in (9, 32):
            stop += 1
        edits.append((start, stop, b"(" if wrap else b""))
        edits.append((end, end, b" catch |" + name + b"| return " + name + (b")" if wrap else b"")))
    # 同一位置结束的多层表达式由内向外闭合。
    out = bytearray()
    pos = 0
    for start, stop, data in sorted(reversed(edits), key=lambda edit: edit[0]):
        if start < pos:
            raise ValueError("overlapping try tokens")
        out.extend(src[pos:start])
        out.extend(data)
        pos = stop
    out.extend(src[pos:])
    return bytes(out), len(sites)


def migrate(compiler, path):
    original = path.read_bytes()
    if not re.search(rb"\btry\b", original):
        return None
    result = subprocess.run([compiler, "dump", "ast", path], capture_output=True, timeout=45,
                            env={**os.environ, "BASALT_DAEMON": "0"})
    if result.returncode:
        raise ValueError(f"{path}: {result.stderr.decode(errors='replace')[:300]}")
    try:
        updated, count = rewrite(original, result.stdout)
    except ValueError as err:
        raise ValueError(f"{path}: {err}") from err
    return (path, original, updated, count) if count else None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compiler", required=True, help="迁移前的编译器路径")
    parser.add_argument("--write", action="store_true")
    parser.add_argument("paths", nargs="+", type=Path)
    args = parser.parse_args()
    files = set()
    for arg in args.paths:
        if not arg.exists():
            parser.error(f"{arg} does not exist")
        files.update(arg.rglob("*.bsl") if arg.is_dir() else [arg])
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        changes = [item for item in pool.map(lambda f: migrate(args.compiler, f), sorted(files)) if item]
    for path, original, updated, count in changes:
        if args.write:
            if path.is_symlink() or path.read_bytes() != original:
                raise ValueError(f"{path} changed or is a link")
            path.write_bytes(updated)
        print(f"{path}: {count}")
    print(f"{len(changes)} files, {sum(c[3] for c in changes)} expressions")


if __name__ == "__main__":
    main()

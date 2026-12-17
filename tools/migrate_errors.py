#!/usr/bin/env python3
"""按语法树的字节范围把旧写法改成 docs/errors.md 的新写法。默认预览，--write 才落盘。

  x catch |e| return e   ->  try x
  x.?                    ->  x.!
  E!T、anyerror!T        ->  !T
  const x = e orelse 离开;  ->  const x = e; if (x == null) 离开;（--orelse 时）
"""
import argparse
import os
import re
import subprocess
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

NODE = re.compile(rb"^( *)(\S.*?) (\d+)-(\d+)(?: (.*))?$")
# catch 左边是这些时 try 可以直接贴上去，别的要加括号
TIGHT = {b"call", b"ident", b"field", b"index", b"await_expr", b"builtin_call", b"slice", b"deref"}


def nodes(tree):
    out = []
    for line in tree.splitlines():
        m = NODE.match(line.rstrip(b"\r"))
        if not m:
            continue
        indent, head, a, b, rest = m.groups()
        words = head.split()
        # 有的行是“角色 种类”（lhs call），有的是“种类 ...”
        out.append((len(indent), words, int(a), int(b), rest or b""))
    return out


def children(all_nodes, i):
    depth = all_nodes[i][0]
    j = i + 1
    while j < len(all_nodes) and all_nodes[j][0] > depth:
        if all_nodes[j][0] == depth + 2:
            yield j
        j += 1


def rewrite(src, tree):
    all_nodes = nodes(tree)
    edits = []
    for i, (_, words, start, end, rest) in enumerate(all_nodes):
        if "unwrap".encode() in words and words[-1] == b"unwrap":
            if src[end - 2:end] == b".?":
                edits.append((end - 1, end, b"!"))
        if words[-1] == b"error_union_type":  # E!T -> !T：去掉错误集，种类交给推断
            kids = [all_nodes[j] for j in children(all_nodes, i)]
            es = next((k for k in kids if k[1][0] == b"set"), None)
            if es and src[es[3]:es[3] + 1] == b"!":
                edits.append((es[2], es[3], b""))
            continue
        if words[-1] != b"catch_expr":
            continue
        op = re.match(rb"(\d+)-(\d+)", rest)
        kids = [all_nodes[j] for j in children(all_nodes, i)]
        cap = next((k for k in kids if k[1][0] == b"capture"), None)
        lhs = next((k for k in kids if k[1][0] == b"lhs"), None)
        rhs_i = next((j for j in children(all_nodes, i) if all_nodes[j][1][0] == b"rhs"), None)
        if not op or not cap or not lhs or rhs_i is None or all_nodes[rhs_i][1][-1] != b"return_expr":
            continue
        name = src[cap[2]:cap[3]]
        value = [all_nodes[j] for j in children(all_nodes, rhs_i)]
        if len(value) != 1 or value[0][1][-1] != b"ident" or src[value[0][2]:value[0][3]] != name:
            continue
        op_start = int(op.group(1))
        left = src[start:op_start].rstrip()
        kind = lhs[1][-1]
        if kind not in TIGHT:
            if not (left.startswith(b"(") and left.endswith(b")")):
                left = b"(" + left + b")"
        if left.startswith(b"try "):
            continue
        edits.append((start, end, None, op_start, left))
    # 由内向外改：后面的先改，嵌套的 catch 留到下一轮
    edits.sort(key=lambda e: (e[0], -e[1]), reverse=True)
    out, floor, count = bytearray(src), len(src) + 1, 0
    for e in edits:
        start, end = e[0], e[1]
        if end > floor:
            continue  # 和已经改过的重叠，下一轮再改
        new = e[2] if e[2] is not None else b"try " + e[4]
        out[start:end] = new
        floor, count = start, count + 1
    return bytes(out), count


LEAVE = re.compile(rb"^(return\b|continue\b|break\b|#unreachable\b|#panic\()")


def leaves(src, all_nodes, i):
    """orelse 右边是不是一定离开"""
    words, start, end = all_nodes[i][1], all_nodes[i][2], all_nodes[i][3]
    if words[-1] != b"block":
        return bool(LEAVE.match(src[start:end]))
    kids = list(children(all_nodes, i))
    return bool(kids) and bool(LEAVE.match(src[all_nodes[kids[-1]][2]:all_nodes[kids[-1]][3]]))


def spread(src, start, parts):
    """几条语句代替一条：原来独占行首的就分行写"""
    line = src.rfind(b"\n", 0, start) + 1
    sep = (b"\n" + src[line:start]) if not src[line:start].strip() else b" "
    if b"\r\n" in src:
        sep = sep.replace(b"\n", b"\r\n")
    return sep.join(parts)


def fresh(src, base, taken):
    name, n = b"found_" + base, 2
    while name in taken or re.search(rb"\b" + name + rb"\b", src):
        name, n = b"found_%s%d" % (base, n), n + 1
    taken.add(name)
    return name


def rewrite_orelse_bound(src, tree):
    """var x = e orelse 离开; 和 t = e orelse 离开;：先取到 found_x 里判空"""
    all_nodes = nodes(tree)
    edits, taken = [], set()
    for i, (_, words, start, end, rest) in enumerate(all_nodes):
        line = src.rfind(b"\n", 0, start) + 1
        if words[0] != b"stmt" or src[line:start].strip():
            continue
        kids = {all_nodes[j][1][0]: j for j in children(all_nodes, i)}
        if words[-1] == b"var_decl" and not rest.endswith(b" const"):
            v = kids.get(b"value")
            m = re.match(rb'"(\w+)" (\d+)-(\d+)', rest)
        elif words[-1] == b"assign":
            v, lhs = kids.get(b"rhs"), kids.get(b"lhs")
            m = None
            if lhs is None or src[all_nodes[lhs][3]:all_nodes[v][2] if v else 0].strip() != b"=":
                continue
        else:
            continue
        if v is None or b"kw_orelse" not in all_nodes[v][4]:
            continue
        sides = {all_nodes[j][1][0]: j for j in children(all_nodes, v)}
        a, b = sides.get(b"lhs"), sides.get(b"rhs")
        if a is None or b is None or not leaves(src, all_nodes, b):
            continue
        left = src[all_nodes[v][2]:all_nodes[b][2]]
        left = left[:left.rindex(b"orelse")].rstrip()
        leave = src[all_nodes[b][2]:all_nodes[b][3]]
        if all_nodes[b][1][-1] != b"block":
            leave += b";"
        if words[-1] == b"var_decl":
            if not m or m.group(1) == b"_":
                continue
            found = fresh(src, m.group(1), taken)
            annot = b""
            if b"type" in kids:
                ty = all_nodes[kids[b"type"]]
                text = src[ty[2]:ty[3]]
                if text.startswith((b"?", b"!")):
                    continue
                annot = b": ?" + text
            head = src[start:all_nodes[v][2]]
            parts = [b"const " + found + annot + b" = " + left + b";",
                     b"if (" + found + b" == null) " + leave,
                     head + found + b";"]
        else:
            target = src[all_nodes[lhs][2]:all_nodes[lhs][3]]
            names = re.findall(rb"[A-Za-z_]\w*", re.sub(rb"\[.*\]", b"", target))
            if not names or target == b"_":
                continue
            found = fresh(src, names[-1], taken)
            parts = [b"const " + found + b" = " + left + b";",
                     b"if (" + found + b" == null) " + leave,
                     target + b" = " + found + (b"" if src[end:end + 1] == b";" else b";")]
        edits.append((start, end, spread(src, start, parts)))
    edits.sort(reverse=True)
    out, floor, count = bytearray(src), len(src) + 1, 0
    for start, end, new in edits:
        if end > floor:
            continue
        out[start:end] = new
        floor, count = start, count + 1
    return bytes(out), count


def rewrite_capture(src, tree):
    """if (x) |v| …（x 是形参或局部常量）->  if (x != null) …，分支里直接用 x"""
    all_nodes = nodes(tree)
    fn_nodes = [i for i, n in enumerate(all_nodes) if b"fn_decl" in n[1]]
    groups = []
    for i, (depth, words, start, end, rest) in enumerate(all_nodes):
        if words[-1] != b"if_expr":
            continue
        kids = list(children(all_nodes, i))
        caps = [j for j in kids if all_nodes[j][1][0] == b"capture"]
        cond = next((j for j in kids if all_nodes[j][1][0] == b"cond"), None)
        then = next((j for j in kids if all_nodes[j][1][0] == b"then"), None)
        # else 上的 |e| 说明条件是错误联合，不归这里
        if len(caps) != 1 or cond is None or then is None or all_nodes[cond][1][-1] != b"ident":
            continue
        if re.search(rb"\belse\s*\|", src[all_nodes[then][3]:end]):
            continue
        cap, c = all_nodes[caps[0]], all_nodes[cond]
        name, x = src[cap[2]:cap[3]], src[c[2]:c[3]]
        if not re.fullmatch(rb"\w+", name) or name == b"_":
            continue
        owner = max((j for j in fn_nodes if j < i and all_nodes[j][2] <= start and all_nodes[j][3] >= end), default=None)
        if owner is None:
            continue
        j, decls = owner + 1, []
        while j < len(all_nodes) and all_nodes[j][0] > all_nodes[owner][0]:
            _, w, s, e, r = all_nodes[j]
            if w[0] == b"param" and (r.startswith(b'"' + x + b'"') or src[s:e] == x):
                decls.append(True)
            elif w[-1] == b"var_decl" and r.startswith(b'"' + x + b'"'):
                decls.append(r.endswith(b" const"))
            j += 1
        if len(decls) != 1 or not decls[0]:
            continue
        # |v| 连同两边的竖线和它前面的空格一起删；|*v|、|.{…}| 不动
        bar_l, bar_r = src.rfind(b"|", 0, cap[2]), src.find(b"|", cap[3])
        if src[bar_l + 1:cap[2]].strip() or src[cap[3]:bar_r].strip():
            continue
        cut = bar_l
        while src[cut - 1:cut] == b" ":
            cut -= 1
        group = [(c[2], c[3], x + b" != null"), (cut, bar_r + 1, b"")]
        k = then
        while k < len(all_nodes) and (k == then or all_nodes[k][0] > all_nodes[then][0]):
            _, w, s, e, _ = all_nodes[k]
            if w[-1] == b"ident" and src[s:e] == name:
                group.append((s, e, x))
            k += 1
        groups.append(group)
    done, flat = [], []
    for group in groups:
        lo, hi = group[0][0], max(e for _, e, _ in group)
        if any(lo < h and hi > l for l, h in done):
            continue  # 嵌套的下一轮再改
        done.append((lo, hi))
        flat += group
    out = bytearray(src)
    for s, e, new in sorted(set(flat), reverse=True):
        out[s:e] = new
    return bytes(out), len(done)


def rewrite_orelse(src, tree):
    all_nodes = nodes(tree)
    edits = []
    for i, (_, words, start, end, rest) in enumerate(all_nodes):
        if words[:2] != [b"stmt", b"var_decl"] or not rest.endswith(b" const"):
            continue
        kids = {all_nodes[j][1][0]: j for j in children(all_nodes, i)}
        v = kids.get(b"value")
        if v is None or b"kw_orelse" not in all_nodes[v][4]:
            continue
        sides = {all_nodes[j][1][0]: j for j in children(all_nodes, v)}
        lhs, rhs = sides.get(b"lhs"), sides.get(b"rhs")
        if lhs is None or rhs is None or not leaves(src, all_nodes, rhs):
            continue
        m = re.match(rb'"(\w+)" (\d+)-(\d+)', rest)
        if not m or m.group(1) == b"_":
            continue
        name = m.group(1)
        head = src[start:all_nodes[v][2]]
        if b"type" in kids:
            ty = all_nodes[kids[b"type"]]
            if src[ty[2]:ty[2] + 1] == b"?":
                continue
            head = src[start:ty[2]] + b"?" + src[ty[2]:all_nodes[v][2]]
        left = src[all_nodes[v][2]:all_nodes[rhs][2]]
        left = left[:left.rindex(b"orelse")].rstrip()
        leave = src[all_nodes[rhs][2]:all_nodes[rhs][3]]
        if all_nodes[rhs][1][-1] != b"block":
            leave += b";"
        line = src.rfind(b"\n", 0, start) + 1
        sep = (b"\n" + src[line:start]) if not src[line:start].strip() else b" "
        if b"\r\n" in src:
            sep = sep.replace(b"\n", b"\r\n")
        edits.append((start, end, head + left + b";" + sep + b"if (" + name + b" == null) " + leave))
    edits.sort(reverse=True)
    out, floor, count = bytearray(src), len(src) + 1, 0
    for start, end, new in edits:
        if end > floor:
            continue
        out[start:end] = new
        floor, count = start, count + 1
    return bytes(out), count


def one(compiler, path, write, mode):
    total = 0
    for _ in range(6):
        src = path.read_bytes()
        if mode is rewrite_capture and b"|" not in src:
            break
        if mode in (rewrite_orelse, rewrite_orelse_bound) and b"orelse" not in src:
            break
        if mode is rewrite and b".?" not in src and b"catch |" not in src and not re.search(rb"[A-Za-z_\]]!", src):
            break
        r = subprocess.run([compiler, "dump", "ast", str(path)], capture_output=True, timeout=120,
                           env={**os.environ, "BASALT_DAEMON": "0"})
        if r.returncode:
            return path, total, r.stderr.decode(errors="replace")[:200]
        new, n = mode(src, r.stdout)
        total += n
        if not n or not write:
            break
        path.write_bytes(new)
    return path, total, None


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--compiler", required=True)
    ap.add_argument("--write", action="store_true")
    ap.add_argument("--orelse", action="store_true", help="改语句级的 orelse")
    ap.add_argument("--bound", action="store_true", help="改 var 声明和赋值里的 orelse")
    ap.add_argument("--capture", action="store_true", help="改条件是局部常量的 if 捕获")
    ap.add_argument("paths", nargs="+", type=Path)
    args = ap.parse_args()
    args.compiler = os.path.abspath(args.compiler)
    files = sorted({f for p in args.paths for f in (p.rglob("*.bsl") if p.is_dir() else [p]) if "basalt-out" not in f.parts})
    with ThreadPoolExecutor(max_workers=8) as pool:
        results = list(pool.map(lambda f: one(args.compiler, f, args.write, rewrite_capture if args.capture else rewrite_orelse_bound if args.bound else rewrite_orelse if args.orelse else rewrite), files))
    bad = [(p, e) for p, _, e in results if e]
    print(f"{sum(n for _, n, _ in results)} sites in {sum(1 for _, n, _ in results if n)} files; {len(bad)} unreadable")
    for p, e in bad[:5]:
        print(p, e)


if __name__ == "__main__":
    main()

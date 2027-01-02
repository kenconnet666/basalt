"""声明了却从来没人读的字段：写了它的人以为有用，其实悄悄不起作用（表格的旧 height、只有球认的 scale）。

    python -X utf8 tools/check/unread_fields.py --exe 编译器 文件夹 [--uses 别的文件夹 …]

靠编译器的索引（basalt dump index 文件夹：每个用处一行，带着声明在哪）。一个用处算不算读看它写成什么样：
  字面量里的 .x = …、.{ .x }，左边的 s.x = … 是写；别的（s.x、s.x += …、解构、&s.x）是读。
按类型反射着读的（#fields / #field）看不出来：列出来的要自己过一遍，不是都有毛病。

--never-set 反过来：有人读、却没有一处写过的开关（检查器的 quiet_warnings，2027-01-01：照它省工夫的代码等于没写）。只看值简单的
（bool、数、文字、可空的）。一个结构体里多半字段都没人写过的，是从 JSON、命令行反射着填的：不逐个列，最后说一声有几个。
"""
import argparse
import os
import re
import subprocess
import sys
from collections import defaultdict
from pathlib import Path

LINE = re.compile(r'^(.*?):(\d+):(\d+)-(\d+):(\d+) (\w+) (.*) -> (.*?):(\d+):(\d+)$')
DECL = re.compile(r'^decl (.*?):(\d+):(\d+) (\w+)$')


def packages(folder):
    """一个包；不是包、里头装着几个包的文件夹（basalt-ui 的 engine）是那几个"""
    folder = Path(folder).resolve()
    return [folder] if (folder / 'package.jsonc').exists() else sorted(p.parent for p in folder.glob('*/package.jsonc'))


def index_of(exe, folder):
    out = subprocess.run([exe, 'dump', 'index', str(folder)], stdin=subprocess.DEVNULL, capture_output=True).stdout
    return out.decode('utf-8', 'replace').splitlines()


def writes_only(text, begin, end):
    """这一处只是写：字面量里给它的值，或者赋值的左边"""
    before, after = text[:begin].rstrip(' \t\r\n'), text[end:].lstrip(' \t\r\n')
    if not before.endswith('.'):
        return True  # 声明自己
    lead = before[:-1]
    set_here = re.match(r'=(?![=>])', after) is not None
    if lead[-1:].isalnum() or lead[-1:] in '_)]!*':  # s.x、f().x、p.*.x、o.!.x
        return set_here
    return set_here or after[:1] in ',}'  # .x = …、简写的 .x


PLAIN = re.compile(r'\w+\s*:\s*(bool|[ui]\d+|usize|isize|f\d+|\[\]const u8|\?[\w.\[\]* ]+?)\s*=\s*(false|true|0|null|""|\.\w+|-?\d+)\s*[,}]')


def may_write(text, begin, end):
    """s.x += 1、&s.x：不是赋值，也会改它"""
    after = text[end:].lstrip(' \t')
    lead = re.search(r'&\s*(const\s+)?[\w.!*()\[\]]*$', text[max(0, begin - 80):begin])
    return re.match(r'(<<|>>|\+%|-%|\*%|[-+*/%|&^])=', after) is not None or lead is not None


def opens_at(text, at):
    """第 at 个字节外面那一层 { 在哪：同一个结构体的字段是同一个数"""
    deep = 0
    for i in range(at - 1, -1, -1):
        if text[i] == '}':
            deep += 1
        elif text[i] == '{':
            if deep == 0:
                return i
            deep -= 1
    return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--exe', required=True)
    ap.add_argument('--uses', nargs='*', default=[])
    ap.add_argument('--never-set', action='store_true')
    ap.add_argument('folder')
    o = ap.parse_args()
    root = Path(o.folder).resolve()
    texts, starts = {}, {}

    def text_of(path):
        if path not in texts:
            raw = Path(path).read_bytes().decode('utf-8', 'replace')
            texts[path] = raw
            starts[path] = [0] + [i + 1 for i, c in enumerate(raw) if c == '\n']
        return texts[path]

    def offset(path, line, col):  # 列按 UTF-8 的字节
        text = text_of(path)
        at = starts[path][line - 1]
        n = 0
        while n < col - 1:
            n += len(text[at].encode('utf-8'))
            at += 1
        return at

    reads, writes, names, locals_at, shorthand = defaultdict(int), defaultdict(int), {}, set(), []
    for folder in [p for x in (root, *o.uses) for p in packages(x)]:
        for row in index_of(o.exe, folder):
            m = LINE.match(row)
            if not m:
                d = DECL.match(row)
                if d and d.group(4) == 'field' and Path(d.group(1)).is_relative_to(root):  # 提都没提到过的
                    file, line, col = d.group(1), int(d.group(2)), int(d.group(3))
                    at = offset(file, line, col)
                    names.setdefault((file, line, col), re.match(r'\w+', text_of(file)[at:]).group(0))
                continue
            path, l0, c0, l1, c1, kind, what, dfile, dl, dc = m.groups()
            if kind == 'local':
                locals_at.add((dfile, dl, dc))
            if kind != 'field' or not Path(dfile).is_relative_to(root):
                continue
            key = (dfile, int(dl), int(dc))
            names[key] = what
            begin, end = offset(path, int(l0), int(c0)), offset(path, int(l1), int(c1))
            if o.never_set:
                if (path, int(l0), int(c0)) == key:
                    continue
                wrote = writes_only(text_of(path), begin, end) or may_write(text_of(path), begin, end)
                (writes if wrote else reads)[key] += 1
                continue
            if writes_only(text_of(path), begin, end):
                writes[key] += 1
                shorthand.append((key, (path, l0, c0)))
            else:
                reads[key] += 1
    for key, at in shorthand:  # 解构的 .{ .x }：同一个位置也是一个局部变量的声明
        if at in locals_at:
            reads[key] += 1
    found = 0
    if o.never_set:
        homes, filled = defaultdict(list), 0
        for key in names:
            homes[key[0], opens_at(text_of(key[0]), offset(*key))].append(key)
        for keys in homes.values():
            dead = [k for k in keys if not writes[k] and reads[k] and PLAIN.match(text_of(k[0])[offset(*k):])]
            if len(dead) * 2 > len(keys):
                filled += 1
                continue
            for path, line, col in sorted(dead):
                key = (path, line, col)
                print(f'{os.path.relpath(path, root)}:{line}  {names[key][:90]}  (read {reads[key]} times)')
                found += 1
        print(f'{found} fields never set; {filled} structs filled from outside (JSON, the command line) left out')
        return
    for key in sorted(names):
        path, line, col = key
        if reads[key] or path.endswith('_test.bsl'):
            continue
        rel = os.path.relpath(path, root)
        print(f'{rel}:{line}  {names[key][:90]}  (written {writes[key]} times)')
        found += 1
    print(f'{found} fields never read')


if __name__ == '__main__':
    sys.exit(main())

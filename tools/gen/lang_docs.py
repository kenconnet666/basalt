"""编译器自带的属性（@inline）和内建（#Vector）的说明：从 docs/syntax.md 抽出来，生成 selfhost/ide/lang_docs.bsl（LSP 的悬停、跳转）。

这些名字在源码里没有声明，文档里那一行就是它们的“声明”（同 TypeScript 的 lib.d.ts、Zig 的语言服务从 langref 生成内建的说明）：
名字以编译器为准（selfhost/front/sema/builtins.bsl 的 builtins 表、selfhost/front/sema/checker.bsl 的 attribute_names），每个名字在 syntax.md
里找出处——表行（| `#名字…`）优先，再是列表项（- `#名字…`），再是正文里第一次写到它的地方（`#名字(`、`#名字`）；
悬停显示那一行（表的几格用 —— 连起来），跳转到那一行。文档里找不到的名字列在最后（文档要补的）。

    python tools/gen/lang_docs.py           # 重新生成
    python tools/gen/lang_docs.py --check   # 生成的和文件里的不一样时退出码 1（tools/check/docs.py 调）
"""
import pathlib
import re
import sys

import bsl_fmt

ROOT = pathlib.Path(__file__).resolve().parents[2]
DOC = ROOT / 'docs' / 'syntax.md'
OUT = ROOT / 'selfhost' / 'ide' / 'lang_docs.bsl'


def names(path, const):
    """basalt 源码里 `pub const 名字 = [_][]const u8{ "a", "b", … };` 的字符串，或者 `[_]Builtin{ .{ .name = "a", … }, … };` 的名字"""
    text = path.read_text(encoding='utf-8')
    m = re.search(r'pub const ' + const + r' = \[_\](\[\]const u8|\w+)\{(.*?)\n?\};\n', text, re.S)
    pat = r'"([A-Za-z_][A-Za-z0-9_]*)"' if m.group(1) == '[]const u8' else r'\.name = "(\w+)"'
    return re.findall(pat, m.group(2))


def plain(line):
    """一行 markdown → 悬停里的一段：表的几格用 —— 连起来"""
    s = line.strip()
    if s.startswith('|'):
        cells = [c.strip() for c in s.strip('|').split(' | ')]
        s = ' —— '.join(c for c in cells if c)
    elif s.startswith('- '):
        s = s[2:]
    return s if len(s) <= 600 else s[:600] + '…'


def find(lines, sigil, name):
    """名字在文档里的出处：(行号, 名字在第几列（UTF-16，都从 1 起）, 那一行)；找不到是 None"""
    word = re.escape(sigil + name) + r'(?![A-Za-z0-9_])'
    pats = [re.compile(r'^\|\s*`' + word), re.compile(r'^\s*-\s*`' + word), re.compile(r'`' + word)]
    for p in pats:
        for i, ln in enumerate(lines):
            m = p.search(ln)
            if m:
                at = m.end() - len(name)
                return i + 1, len(ln[:at].encode('utf-16-le')) // 2 + 1, ln
    return None


def bsl_string(s):
    return '"' + s.replace('\\', '\\\\').replace('"', '\\"') + '"'


def generate():
    lines = DOC.read_text(encoding='utf-8').split('\n')
    out = ['//*',
           '生成的（tools/gen/lang_docs.py 从 docs/syntax.md 抽的，别手改；文档改了重跑它，tools/check/docs.py 查是不是同步）：',
           '编译器自带的属性（@inline）、内建（#Vector）在文档里的出处和那一行——LSP 的悬停显示它、跳转到那一行（ide/queries.bsl）。',
           '*//',
           '',
           '// 一个名字：在 docs/syntax.md 的第几行、第几列（从 1 起，列按 UTF-16），那一行的文字',
           'pub const Doc = struct { name: []const u8, line: u32, column: u32, text: []const u8 };',
           '']
    missing = []
    for title, sigil, src, const in (('attributes', '@', ROOT / 'selfhost/front/sema/checker.bsl', 'attribute_names'),
                                     ('builtins', '#', ROOT / 'selfhost/front/sema/builtins.bsl', 'builtins')):
        out.append(f'pub const {title} = [_]Doc{{')
        extra = {'TypeKind'} if sigil == '#' else set()  # 写不出来、但悬停里会显示的类型
        for n in sorted(set(names(src, const)) | extra):
            hit = find(lines, sigil, n)
            if not hit:
                missing.append(sigil + n)
                continue
            line, column, text = hit
            out.append(f'    .{{ .name = {bsl_string(n)}, .line = {line}, .column = {column}, .text = {bsl_string(plain(text))} }},')
        out.append('};')
        out.append('')
    out.append('// 名字 → 它的出处（没有的是 null）')
    out.append('pub fn find(list: []const Doc, name: []const u8) ?Doc {')
    out.append('    for d in list {')
    out.append('        if (d.name == name) return d;')
    out.append('    }')
    out.append('    return null;')
    out.append('}')
    if missing:
        out.append('')
        out.append('// 文档里还找不到出处的（要补）：' + '、'.join(missing))
    return '\n'.join(out) + '\n', missing


def main():
    text, missing = generate()
    if '--check' in sys.argv:
        old = OUT.read_text(encoding='utf-8') if OUT.exists() else ''
        if ''.join(old.split()) != ''.join(text.split()):  # 换行、空格归 basalt fmt 管，只比内容
            print('selfhost/ide/lang_docs.bsl is out of date: run python tools/gen/lang_docs.py')
            sys.exit(1)
        return
    OUT.write_bytes(text.encode('utf-8'))
    bsl_fmt.fmt(OUT)
    print(f'wrote {OUT.relative_to(ROOT)}; not in the docs: {len(missing)}', ' '.join(missing[:40]))


if __name__ == '__main__':
    main()

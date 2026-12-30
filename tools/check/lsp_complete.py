"""补全给得准不准：拿真实代码里的名字，删到只剩头几个字母再问补全，看原来那个名字在不在表里、排第几。

    python tools/check/lsp_complete.py selfhost/ide --exe build/win-debug/basalt.exe          # 每个文件挑 20 处
    python tools/check/lsp_complete.py ide --root C:/code/basalt-ui --n 40 --keep 0,2 --tail  # 这一行后面的也删掉（正在写新的一行）
    python tools/check/lsp_complete.py … --show 30                                            # 列出头 30 处没给的

两种写法：默认只删名字的后半截（改一个现成的名字）；--tail 连这一行后面的一起删、没关上的括号补上（写新的一行，编辑器会配好括号）。
排第几：按服务端给的 sortText 排、再按打了的字母筛（同编辑器），在它前面的有几个。
--unimport：把文件里点名 import 的一个名字从 import 里删掉，在用到它的地方打头三个字母——应当还给它，选了补回来的是原来那条 import。
正在起的名字（声明）不算；关键字、基本类型、内建不算（lsp_coverage.py 的 names）。
"""

import argparse
import collections
import pathlib
import random
import re
import statistics
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import lsp_coverage as cov  # noqa: E402

DECLARATION = 1  # 语义记号的修饰（selfhost/ide/queries.bsl 的 m_declaration）
OPEN = {'(': ')', '[': ']', '{': '}'}


def close_up(s):
    """s（一行光标以前的）里没关上的括号，照编辑器配好的样子"""
    stack, i = [], 0
    while i < len(s):
        c = s[i]
        if s.startswith('//', i):
            break
        if c in '"\'':
            i = cov.string_end(s, i) + 1
            continue
        if c in OPEN:
            stack.append(OPEN[c])
        elif c in ')]}' and stack:
            stack.pop()
        i += 1
    return ''.join(reversed(stack))


def even(s):
    """这一行的括号自己配得上（不然删掉后半行会让下面的都错开）"""
    depth, i = 0, 0
    while i < len(s):
        if s.startswith('//', i):
            break
        if s[i] in '"\'':
            i = cov.string_end(s, i) + 1
            continue
        depth += (s[i] in '([{') - (s[i] in ')]}')
        if depth < 0:
            return False
        i += 1
    return depth == 0


def where(line, col):
    """这个名字在什么位置：分开算准头"""
    before = line[:col].rstrip()
    if line.lstrip().startswith(('import ', 'pub import ', 'auto import ')):
        return 'import'
    if before.endswith('.'):
        return '.name' if before[:-1].rstrip()[-1:] in ('', '{', '(', ',', '=', ':', '[', '>', '|', '&', '!', '?') or before[:-1].endswith(' ') else 'x.name'
    if before.endswith((':', '->')) or before.endswith(('*', '?', ']')):
        return 'type'
    return 'name'


PICK = re.compile(r'^(import\s+([\w.]+))\.\{([^}]*)\};', re.M)


def unimported(a, files):
    rnd = random.Random(a.seed)
    lsp = cov.Lsp([str((cov.ROOT / a.exe).resolve()), 'lsp'], open(cov.ROOT / 'basalt-out' / 'lsp_complete.log', 'wb'), {})
    asked = given = same = 0
    ranks, bad, times = [], [], []
    try:
        for f in files:
            text = f.read_text(encoding='utf-8')
            uri = f.as_uri()
            uses = collections.defaultdict(list)
            for ln, c, w in cov.names(text):
                if not text.split('\n')[ln].lstrip().startswith(('import ', 'pub import ', 'auto import ')):
                    uses[w].append((ln, c))
            spots = []
            for m in PICK.finditer(text):
                items = [x.strip() for x in m.group(3).split(',') if x.strip()]
                spots += [(m, items, x) for x in items if ' as ' not in x and uses.get(x) and len(x) > 3]
            if not spots:
                continue
            lsp.open(uri, text)
            version = 2
            for m, items, name in rnd.sample(spots, min(a.n, len(spots))):
                left = [x for x in items if x != name]
                new = f'{m.group(1)}.{{{", ".join(left)}}};' if left else ''  # 换行都留着：行号不变
                new += '\n' * (m.group(0).count('\n') - new.count('\n'))
                lines = (text[:m.start()] + new + text[m.end():]).split('\n')
                ln, c = rnd.choice(uses[name])
                if text.count('\n', 0, m.start()) <= ln <= text.count('\n', 0, m.end()):  # 占几行的 import 自己
                    continue
                if not lines[ln].isascii():
                    continue
                lines[ln] = lines[ln][:c + 3] + lines[ln][c + len(name):]
                lsp.send('textDocument/didChange', {'textDocument': {'uri': uri, 'version': version}, 'contentChanges': [{'text': '\n'.join(lines)}]}, notify=True)
                version += 1
                t0 = time.perf_counter()
                got = lsp.call('textDocument/completion', {'textDocument': {'uri': uri}, 'position': {'line': ln, 'character': c + 3}}) or {}
                times.append(time.perf_counter() - t0)
                items2 = sorted(got.get('items', []), key=lambda x: x.get('sortText') or x['label'])
                asked += 1
                mine = [(i, x) for i, x in enumerate(items2) if x['label'] == name]
                place = f'{f.name}:{ln + 1} {name}  |  {lines[ln].strip()[:80]}'
                if not mine:
                    bad.append(f'{place}  not given ({len(items2)})')
                    continue
                given += 1
                ranks.append(mine[0][0])
                edits = [e['newText'] for _, x in mine for e in x.get('additionalTextEdits') or []]
                want = [f', {name}'] if left else [f'import {m.group(2)}.{{{name}}};']
                if any(e.strip() == w.strip() for e in edits[:1] for w in want):
                    same += 1
                else:
                    bad.append(f'{place}  {edits[:3]}  was {m.group(2)}')
            lsp.close_doc(uri)
    finally:
        lsp.close()
    print(f'{asked} names taken out of an import: {given / max(1, asked):.1%} still offered, {same / max(1, asked):.1%} put the same import back first')
    if ranks:
        times.sort()
        print(f'place in the list: median {statistics.median(ranks) + 1:.0f}; {len(times)} requests, median {statistics.median(times) * 1000:.0f} ms, slowest {times[-1] * 1000:.0f} ms')
    print('\n'.join('  ' + x for x in bad[:a.show]))


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('paths', nargs='+')
    ap.add_argument('--exe', default=str(cov.ROOT / 'build/win-debug/basalt.exe'))
    ap.add_argument('--root', default=None)
    ap.add_argument('--n', type=int, default=20, help='每个文件挑几处')
    ap.add_argument('--keep', default='0,1,2', help='留头几个字母（逗号分开，每样都问）')
    ap.add_argument('--tail', action='store_true', help='这一行后面的一起删')
    ap.add_argument('--unimport', action='store_true', help='量还没 import 的名字给不给、补的 import 对不对')
    ap.add_argument('--seed', type=int, default=1)
    ap.add_argument('--show', type=int, default=0, help='列出前 N 处没给的')
    ap.add_argument('--slow', type=int, default=0, help='列出最慢的 N 处')
    ap.add_argument('--low', type=int, default=0, help='列出前 N 处排在 10 名以后的')
    a = ap.parse_args()
    if a.root:
        cov.WORKSPACE = pathlib.Path(a.root).resolve()
    files = []
    for p in a.paths:
        p = (cov.WORKSPACE / p).resolve()
        files += sorted(p.rglob('*.bsl')) if p.is_dir() else [p]
    if a.unimport:
        return unimported(a, files)
    keeps = [int(k) for k in a.keep.split(',')]
    rnd = random.Random(a.seed)
    log = cov.ROOT / 'basalt-out' / 'lsp_complete.log'
    log.parent.mkdir(exist_ok=True)
    lsp = cov.Lsp([str((cov.ROOT / a.exe).resolve()), 'lsp'], open(log, 'wb'), {})
    ranks = collections.defaultdict(list)  # (位置, 留几个字母) → 排第几（没给是 None）
    times, missing, low, slow = [], [], [], []
    try:
        for f in files:
            text = f.read_text(encoding='utf-8')
            lines = text.split('\n')
            uri = f.as_uri()
            lsp.open(uri, text)
            data = lsp.call('textDocument/semanticTokens/full', {'textDocument': {'uri': uri}}) or {}
            decl = {k for k, (_, mods) in cov.tokens(data.get('data', [])).items() if mods & DECLARATION}
            spots = [(ln, c, w) for ln, c, w in cov.names(text) if (ln, c) not in decl and len(w) > 2 and lines[ln].isascii()
                     and (not a.tail or even(lines[ln]))]
            version = 2
            for ln, c, w in rnd.sample(spots, min(a.n, len(spots))):
                line = lines[ln]
                kind = where(line, c)
                for k in keeps:
                    if k >= len(w):
                        continue
                    head = line[:c + k]
                    now = head + (close_up(head) if a.tail else line[c + len(w):])
                    lsp.send('textDocument/didChange', {'textDocument': {'uri': uri, 'version': version},
                             'contentChanges': [{'text': '\n'.join(lines[:ln] + [now] + lines[ln + 1:])}]}, notify=True)
                    version += 1
                    t0 = time.perf_counter()
                    got = lsp.call('textDocument/completion', {'textDocument': {'uri': uri}, 'position': {'line': ln, 'character': c + k}}) or {}
                    times.append(time.perf_counter() - t0)
                    slow.append((times[-1], f'{f.name}:{ln + 1}:{c + 1} [{kind} {k}] {now.strip()[:110]}'))
                    items = got.get('items', []) if isinstance(got, dict) else got
                    items = sorted(items, key=lambda x: x.get('sortText') or x['label'])
                    at = next((i for i, x in enumerate(items) if x['label'] == w), None)
                    ranks[(kind, k)].append(at)
                    place = f'{f.name}:{ln + 1}:{c + 1} [{kind} {k}] {w}  |  {now.strip()[:110]}'
                    if at is None:
                        missing.append(f'{place}  ({len(items)} given)')
                    elif at >= 10 and k:
                        low.append(f'#{at + 1} {place}')
            lsp.close_doc(uri)
    finally:
        lsp.close()
    print(f'{"":8} {"letters":>7} {"asked":>6} {"given":>7} {"first":>7} {"top 5":>7} {"top 10":>7}')
    for (kind, k), rs in sorted(ranks.items()):
        n = len(rs)
        got = [r for r in rs if r is not None]
        print(f'{kind:8} {k:7} {n:6} {len(got) / n:7.1%} {sum(r == 0 for r in got) / n:7.1%} {sum(r < 5 for r in got) / n:7.1%} {sum(r < 10 for r in got) / n:7.1%}')
    if times:
        times.sort()
        print(f'{len(times)} requests, median {statistics.median(times) * 1000:.0f} ms, p95 {times[int(len(times) * .95) - 1] * 1000:.0f} ms, slowest {times[-1] * 1000:.0f} ms')
    for t, place in sorted(slow, reverse=True)[:a.slow]:
        print(f'{t * 1000:6.0f} ms  {place}')
    for title, xs, n in (('not given', missing, a.show), ('given, but far down', low, a.low)):
        if n and xs:
            print(f'\n{title}: {len(xs)}')
            print('\n'.join('  ' + x for x in xs[:n]))


if __name__ == '__main__':
    main()

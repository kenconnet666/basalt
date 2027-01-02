"""basalt lsp 久开着会不会涨内存、越改越慢：开几个文件，照人的样子连着改几千次，隔一段量一次

    python tools/check/lsp_soak.py --exe build/win-debug/basalt-b2.exe --root C:/code/basalt-ui kit/editor/code_editor.bsl dom/tree.bsl
    python tools/check/lsp_soak.py --exe … --edits 3000 --pause 0.03 selfhost/front/sema/exprs.bsl

每次改一处：在一行末尾打几个字再删掉、把一个名字改一个字母再改回去、加一个函数、删一行再放回去、切到另一个文件；每改一次问一回着色，
有时问悬停、补全。每 --every 次打一行：工作集、这一段里每次改完到拿到新着色的中位数和最慢。末尾回到原来的字，
问题数要和开头一样；涨了的内存超过 --grow（默认开头热身以后的 60%）就算没过。
"""

import argparse
import os
import pathlib
import random
import statistics
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import lsp_bench as bench  # noqa: E402
import lsp_coverage as cov  # noqa: E402


class File:
    def __init__(self, lsp, path):
        self.lsp, self.uri = lsp, path.as_uri()
        self.first = self.lines = path.read_text(encoding='utf-8').split('\n')
        self.version = 1
        lsp.open(self.uri, '\n'.join(self.lines))

    def put(self, lines):
        self.version += 1
        self.lines = lines
        self.lsp.send('textDocument/didChange', {'textDocument': {'uri': self.uri, 'version': self.version},
                                                 'contentChanges': [{'text': '\n'.join(lines)}]}, notify=True)

    def ask(self, method, **more):
        return self.lsp.call('textDocument/' + method, {'textDocument': {'uri': self.uri}, **more})


KINDS = ['end of a line', 'a letter in a name', 'a new function', 'a line gone', 'a comment line']


def one_edit(r, f):
    """改一处；给（第几种，放回去的样子）"""
    was = f.lines
    n = r.randrange(len(was))
    kind = r.randrange(5)
    if kind == 0:  # 行尾打几个字
        f.put(was[:n] + [was[n] + r.choice([' x', ' + 1', '.', ' // 说明', ' {', ');'])] + was[n + 1:])
    elif kind == 1:  # 一个名字里多一个字母
        words = [i for i, c in enumerate(was[n]) if c.isalpha() and c.isascii()]
        if not words:
            return kind, was
        i = r.choice(words)
        f.put(was[:n] + [was[n][:i] + 'q' + was[n][i:]] + was[n + 1:])
    elif kind == 2:  # 末尾加一个函数，留一会儿
        f.put(was + ['', 'fn soak_%d(n: u32) u32 {' % r.randrange(10 ** 6), '    var sum: u32 = 0;',
                     '    for i in [0..n) { sum += i; }', '    return sum;', '}'])
    elif kind == 3:  # 删一行
        f.put(was[:n] + was[n + 1:])
    else:  # 加一行
        f.put(was[:n] + ['    // %d' % r.randrange(10 ** 6)] + was[n:])
    return kind, was


def main():
    p = argparse.ArgumentParser()
    p.add_argument('files', nargs='+')
    p.add_argument('--exe', required=True)
    p.add_argument('--root', default=str(cov.ROOT))
    p.add_argument('--edits', type=int, default=1500)
    p.add_argument('--every', type=int, default=150)
    p.add_argument('--pause', type=float, default=0.0, help='每次改完停多久（秒）')
    p.add_argument('--grow', type=float, default=0.6)
    p.add_argument('--seed', type=int, default=1)
    o = p.parse_args()
    root = pathlib.Path(o.root)
    r = random.Random(o.seed)
    os.makedirs(cov.ROOT / 'basalt-out', exist_ok=True)
    exe = pathlib.Path(o.exe).resolve()
    core = exe.with_name('basalt-core.exe')  # 装着的那个 basalt.exe 只是个壳，量的要是干活的
    if exe.name == 'basalt.exe' and core.exists():
        exe = core
    lsp = cov.Lsp([str(exe), 'lsp'], open(cov.ROOT / 'basalt-out' / 'lsp_soak.log', 'wb'), {})
    bad = False
    try:
        files = [File(lsp, root / f) for f in o.files]
        for f in files:
            f.ask('semanticTokens/full')
        begin = [len(f.ask('semanticTokens/full')['data']) for f in files]
        warm = None
        lat = []
        by = {}  # 每种改法：改了以后、放回去以后各等多久
        for k in range(1, o.edits + 1):
            f = r.choice(files)
            kind, back = one_edit(r, f)
            for step in (0, 1):  # 改了、放回去，各问一次
                t = time.perf_counter()
                f.ask('semanticTokens/full')
                lat.append(time.perf_counter() - t)
                by.setdefault(KINDS[kind] + (', put back' if step else ''), []).append(lat[-1])
                if r.random() < 0.3:
                    n = r.randrange(len(f.lines))
                    at = {'line': n, 'character': min(len(f.lines[n]), 8)}
                    f.ask(r.choice(['hover', 'completion', 'definition']), position=at)
                if o.pause:
                    time.sleep(o.pause)
                if step == 0:
                    f.put(back)
            if k % o.every == 0:
                now, peak = bench.memory(lsp.p.pid)
                lat.sort()
                print('%6d edits  %6.0f MB (peak %6.0f)  p50 %4.0f ms  p95 %4.0f  max %5.0f' % (
                    k, now / 2 ** 20, peak / 2 ** 20, statistics.median(lat) * 1e3, lat[int(len(lat) * 0.95)] * 1e3,
                    lat[-1] * 1e3), flush=True)
                lat = []
                warm = warm or now
        for name, xs in sorted(by.items()):
            xs.sort()
            print('  %-32s p50 %5.0f ms  p95 %5.0f  max %5.0f  (%d)' % (
                name, statistics.median(xs) * 1e3, xs[int(len(xs) * 0.95)] * 1e3, xs[-1] * 1e3, len(xs)))
        end = [len(f.ask('semanticTokens/full')['data']) for f in files]
        now, _ = bench.memory(lsp.p.pid)
        if end != begin:
            print('tokens differ from the start: %s, was %s' % (end, begin))
            bad = True
        if warm and now > warm * (1 + o.grow):
            print('memory grew from %.0f MB to %.0f MB' % (warm / 2 ** 20, now / 2 ** 20))
            bad = True
    finally:
        lsp.close()
    print('soak: %s' % ('FAILED' if bad else 'ok'))
    sys.exit(1 if bad else 0)


if __name__ == '__main__':
    main()

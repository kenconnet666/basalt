"""basalt lsp 的编辑器体感：照编辑器的顺序打开、悬停、改文件，量时间和内存（LSP 优化前后对比用同一个场景）。

    python tools/check/lsp_bench.py --exe build/win-debug/basalt-base.exe
    python tools/check/lsp_bench.py --exe build/win-debug/basalt-b2.exe --runs 3      # 跑三遍取中位数
    python tools/check/lsp_bench.py --exe … --file C:/code/basalt-query/tests/java_query_test.bsl --root C:/code/basalt-query
                                                      # 只开这个文件，每种请求各问几十处，量每种的延迟（找哪种请求慢、哪个文件慢）

场景（都在本仓库里）：
- 冷打开：第一个文件（selfhost 的大文件）从 didOpen 到拿到语义着色——要从头查整个程序
- 同包再打开：同一个包里的另一个文件（应当共用上一份分析）
- 别的包打开：std 里的文件（另一份分析）
- 悬停：第一个文件里的名字一个一个问（不成批），每个的延迟取 p50 / p95 / 最大
- 改了以后：改一行注释，马上问悬停，到拿到新一版分析的结果为止（含防抖）
- 连着改：250 ms 一次改 5 次（比防抖的 150 ms 慢：每次都触发重查，像一般的打字），再问悬停（旧的分析没取消的话要等它们跑完）
- 内存：开着 8 个文件（两个包）时进程的工作集和峰值
"""

import argparse
import ctypes
import os
import pathlib
import statistics
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import lsp_coverage as cov  # noqa: E402  Lsp 客户端、名字的切分

ROOT = cov.ROOT
FIRST = 'selfhost/front/sema/exprs.bsl'
SAME_PACKAGE = 'selfhost/front/sema/calls.bsl'
OTHER_PACKAGE = 'std/core/collections/hash_map.bsl'
MORE = ['selfhost/front/sema/code_index.bsl', 'selfhost/ide/queries.bsl', 'std/core/fmt/json.bsl',
        'std/io/net/index.bsl', 'selfhost/driver/build/index.bsl']


def memory(pid):
    """进程的 (工作集, 峰值工作集)，字节"""
    if os.name == 'nt':
        class Counters(ctypes.Structure):
            _fields_ = [('cb', ctypes.c_ulong), ('PageFaultCount', ctypes.c_ulong), ('PeakWorkingSetSize', ctypes.c_size_t),
                        ('WorkingSetSize', ctypes.c_size_t), ('QuotaPeakPagedPoolUsage', ctypes.c_size_t),
                        ('QuotaPagedPoolUsage', ctypes.c_size_t), ('QuotaPeakNonPagedPoolUsage', ctypes.c_size_t),
                        ('QuotaNonPagedPoolUsage', ctypes.c_size_t), ('PagefileUsage', ctypes.c_size_t), ('PeakPagefileUsage', ctypes.c_size_t)]
        h = ctypes.windll.kernel32.OpenProcess(0x0410, False, pid)  # QUERY_INFORMATION | VM_READ
        c = Counters()
        c.cb = ctypes.sizeof(c)
        ctypes.windll.psapi.GetProcessMemoryInfo(h, ctypes.byref(c), c.cb)
        ctypes.windll.kernel32.CloseHandle(h)
        return c.WorkingSetSize, c.PeakWorkingSetSize
    now = peak = 0
    for line in open('/proc/%d/status' % pid):
        if line.startswith('VmRSS:'):
            now = int(line.split()[1]) * 1024
        elif line.startswith('VmHWM:'):
            peak = int(line.split()[1]) * 1024
    return now, peak


def uri(rel):
    return (ROOT / rel).as_uri()


def open_timed(lsp, rel):
    """打开到拿到语义着色的秒数（服务端的请求等这一版分析装上才回）"""
    text = (ROOT / rel).read_text(encoding='utf-8')
    t0 = time.perf_counter()
    lsp.open(uri(rel), text)
    lsp.call('textDocument/semanticTokens/full', {'textDocument': {'uri': uri(rel)}})
    return time.perf_counter() - t0


def hover(lsp, rel, ln, c):
    return lsp.call('textDocument/hover', {'textDocument': {'uri': uri(rel)}, 'position': {'line': ln, 'character': c}})


def change(lsp, rel, text, version):
    lsp.send('textDocument/didChange', {'textDocument': {'uri': uri(rel), 'version': version}, 'contentChanges': [{'text': text}]}, notify=True)


def one_run(cmd):
    lsp = cov.Lsp(cmd, open(ROOT / 'basalt-out' / 'lsp_bench.log', 'wb'), {})
    r = {}
    try:
        r['open cold'] = open_timed(lsp, FIRST)
        r['open same package'] = open_timed(lsp, SAME_PACKAGE)
        r['open other package'] = open_timed(lsp, OTHER_PACKAGE)
        text = (ROOT / FIRST).read_text(encoding='utf-8')
        names = cov.names(text)[:300]
        lat = []
        for ln, c, _ in names:
            t0 = time.perf_counter()
            hover(lsp, FIRST, ln, c)
            lat.append(time.perf_counter() - t0)
        lat.sort()
        r['hover p50'] = statistics.median(lat)
        r['hover p95'] = lat[int(len(lat) * 0.95) - 1]
        r['hover max'] = lat[-1]
        ln, c, _ = names[len(names) // 2]
        # 改一行注释（行号不动：末尾加），马上问悬停：服务端等这一版查完才回
        t0 = time.perf_counter()
        change(lsp, FIRST, text + '\n// bench 1\n', 2)
        hover(lsp, FIRST, ln, c)
        r['after one edit'] = time.perf_counter() - t0
        t0 = time.perf_counter()
        for k in range(5):
            change(lsp, FIRST, text + '\n// bench burst %d\n' % k, 3 + k)
            time.sleep(0.25)
        hover(lsp, FIRST, ln, c)
        r['after 5 edits, 250 ms apart'] = time.perf_counter() - t0
        change(lsp, FIRST, text, 9)
        for rel in MORE:
            open_timed(lsp, rel)
        hover(lsp, FIRST, ln, c)
        now, peak = memory(lsp.p.pid)
        r['memory, 8 files open (GB)'] = now / 2 ** 30
        r['peak memory (GB)'] = peak / 2 ** 30
    finally:
        lsp.close()
    return r


def one_file(cmd, path, slow=0):
    """开一个文件：打开、每种请求在几十个名字上各问一次、改一行以后多久有新的"""
    lsp = cov.Lsp(cmd, open(ROOT / 'basalt-out' / 'lsp_bench.log', 'wb'), {})
    text = path.read_text(encoding='utf-8')
    doc = {'uri': path.as_uri()}
    rows = []

    def timed(name, reqs):
        lat = []
        for m, p in reqs:
            t0 = time.perf_counter()
            lsp.call(m, p)
            lat.append(time.perf_counter() - t0)
            if slow and lat[-1] * 1000 > slow and 'position' in p:
                at = p['position']
                print('  slow %6.0f ms  %s  %d:%d  %s' % (lat[-1] * 1000, name, at['line'] + 1, at['character'], text.split('\n')[at['line']].strip()[:90]))
        lat.sort()
        rows.append((name, statistics.median(lat), lat[int(len(lat) * 0.95) - 1] if len(lat) > 1 else lat[0], lat[-1], len(lat)))

    try:
        t0 = time.perf_counter()
        lsp.open(doc['uri'], text)
        timed('semanticTokens', [('textDocument/semanticTokens/full', {'textDocument': doc})])
        rows[-1] = ('open → tokens',) + (time.perf_counter() - t0,) * 3 + (1,)
        whole = {'start': {'line': 0, 'character': 0}, 'end': {'line': text.count('\n'), 'character': 0}}
        for name in ('semanticTokens/full', 'documentSymbol', 'foldingRange', 'inlayHint', 'codeAction', 'diagnostic'):
            p = {'textDocument': doc}
            if name == 'inlayHint':
                p['range'] = whole
            if name == 'codeAction':
                p.update(range={'start': whole['start'], 'end': whole['start']}, context={'diagnostics': []})
            timed(name, [('textDocument/' + name, p)] * 3)
        names = cov.names(text)
        some = names[::max(1, len(names) // 60)][:60]
        spots = [{'textDocument': doc, 'position': {'line': ln, 'character': c + 1}} for ln, c, _ in some]
        for name in ('hover', 'definition', 'references', 'documentHighlight', 'completion', 'signatureHelp', 'prepareRename'):
            timed(name, [('textDocument/' + name, dict(p, context={'includeDeclaration': True})) for p in spots])
        lines = text.split('\n')
        # 三处不同的函数里各插一行注释（缩进着的分号结尾的行后面），再在文件末尾、函数外面加一行
        inside = [i for i, x in enumerate(lines) if x.startswith('    ') and not x.startswith('     ') and x.endswith(';')]
        version = 2
        for name, places in (('edit in fn → hover', [inside[len(inside) * k // 4] for k in (1, 2, 3)] if inside else []), ('edit outside → hover', [len(lines) - 1])):
            lat = []
            for i in places:
                new = '\n'.join(lines[:i + 1] + ['    // bench %d' % version] + lines[i + 1:])
                t0 = time.perf_counter()
                lsp.send('textDocument/didChange', {'textDocument': dict(doc, version=version), 'contentChanges': [{'text': new}]}, notify=True)
                lsp.call('textDocument/hover', spots[0])
                lat.append(time.perf_counter() - t0)
                version += 1
            if lat:
                lat.sort()
                rows.append((name, statistics.median(lat), lat[-1], lat[-1], len(lat)))
        now, peak = memory(lsp.p.pid)
    finally:
        lsp.close()
    print('%s  (%d names)' % (path, len(names)))
    print('  %-22s %10s %10s %10s' % ('request', 'p50 ms', 'p95 ms', 'max ms'))
    for name, p50, p95, top, n in rows:
        print('  %-22s %10.1f %10.1f %10.1f' % (name, p50 * 1000, p95 * 1000, top * 1000))
    print('  memory %.2f GB, peak %.2f GB' % (now / 2 ** 30, peak / 2 ** 30))


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('--exe', required=True)
    ap.add_argument('--runs', type=int, default=1)
    ap.add_argument('--file', help='只量这一个文件的各种请求')
    ap.add_argument('--slow', type=float, default=0, help='超过这么多毫秒的请求列出位置（--file 用）')
    ap.add_argument('--root', help='编辑器打开的项目目录（--file 用；默认本仓库）')
    a = ap.parse_args()
    exe = pathlib.Path(a.exe)
    if not exe.is_absolute():
        exe = ROOT / exe
    if a.file:
        if a.root:
            cov.WORKSPACE = pathlib.Path(a.root).resolve()
        return one_file([str(exe), 'lsp'], pathlib.Path(a.file).resolve(), a.slow)
    runs = [one_run([str(exe), 'lsp']) for _ in range(a.runs)]
    print('%s  (%d run%s, median)' % (exe.name, a.runs, '' if a.runs == 1 else 's'))
    for k in runs[0]:
        v = statistics.median(r[k] for r in runs)
        unit = '' if 'GB' in k else (' ms' if v < 1 else ' s')
        shown = v * 1000 if unit == ' ms' else v
        print('  %-28s %8.2f%s' % (k, shown, unit))


if __name__ == '__main__':
    main()
